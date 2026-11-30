"""G7e Scale-Up Lambda - launches on-demand RTX PRO 6000 runners in another region.

The multi-runner module only launches into var.aws_region, and us-west-2 has had
no g7e capacity for days at a time. This Lambda takes the pool's queued jobs from
the home region's event bus and launches into TARGET_REGION instead.

For each queued job it:
  1. refuses (retryable) when the pool already has MAX_INSTANCES pending/running,
  2. tries INSTANCE_TYPES in order (cheapest first), each across the configured
     subnets in random order, and launches one on-demand instance.
If every type and subnet is out of capacity, it raises ScaleError so SQS retries.

Instances run one ephemeral runner and power off (terminate) after their job or
after an idle timeout; see templates/user-data-ephemeral-xregion.sh. This Lambda
therefore never scales down.

Reserved concurrency is 1 (see g7e-runners.tf), so the count-then-launch check
cannot race with itself and overshoot MAX_INSTANCES.
"""

import json
import logging
import os
import random
from typing import Any, Dict, List

import boto3
from botocore.exceptions import ClientError

logger = logging.getLogger()
logger.setLevel(logging.INFO)

TARGET_REGION = os.environ.get('TARGET_REGION', 'us-east-2')
ENVIRONMENT = os.environ.get('ENVIRONMENT', 'flashinfer')
LAUNCH_TEMPLATE_NAME = os.environ.get('LAUNCH_TEMPLATE_NAME')
SUBNET_IDS = [s for s in os.environ.get('SUBNET_IDS', '').split(',') if s]
INSTANCE_TYPES = [t for t in os.environ.get('INSTANCE_TYPES', '').split(',') if t]
MAX_INSTANCES = int(os.environ.get('MAX_INSTANCES', '4'))
POOL_TAG = os.environ.get('POOL_TAG', 'gpu-g7e-ondemand')
RUNNER_NAME_PREFIX = os.environ.get('RUNNER_NAME_PREFIX', 'flashinfer-g7e-')

# Errors that mean "this type/AZ has no room right now"; try the next one.
CAPACITY_ERRORS = {
    'InsufficientInstanceCapacity',
    'InstanceLimitExceeded',
    'VcpuLimitExceeded',
    'Unsupported',  # instance type not offered in this AZ
}
# Errors worth retrying the whole job for later (via SQS).
RETRY_ERRORS = CAPACITY_ERRORS | {'RequestLimitExceeded', 'ServiceUnavailable', 'InternalError'}

ec2 = boto3.client('ec2', region_name=TARGET_REGION)


class ScaleError(Exception):
    """Error that triggers SQS retry."""


def active_instance_count() -> int:
    """Pool instances that are pending or running (stopping ones are on their way out)."""
    count = 0
    paginator = ec2.get_paginator('describe_instances')
    for page in paginator.paginate(Filters=[
        {'Name': 'tag:RunnerPool', 'Values': [POOL_TAG]},
        {'Name': 'instance-state-name', 'Values': ['pending', 'running']},
    ]):
        for reservation in page.get('Reservations', []):
            count += len(reservation.get('Instances', []))
    return count


def build_tags(job_info: Dict[str, Any], instance_type: str) -> List[Dict[str, str]]:
    tags = [
        {'Key': 'Name', 'Value': f'{ENVIRONMENT}-g7e-action-runner'},
        {'Key': 'RunnerPool', 'Value': POOL_TAG},  # Cost Explorer + the cap above
        {'Key': 'ghr:Application', 'Value': 'github-action-runner'},
        {'Key': 'ghr:created_by', 'Value': 'g7e-scale-up-lambda'},
        {'Key': 'ghr:environment', 'Value': ENVIRONMENT},
        {'Key': 'ghr:runner_name_prefix', 'Value': RUNNER_NAME_PREFIX},
        {'Key': 'ghr:instance_type', 'Value': instance_type},
        {'Key': 'Environment', 'Value': ENVIRONMENT},
        {'Key': 'Project', 'Value': 'FlashInfer'},
        # The runner's instance role may only tag instances carrying this tag.
        {'Key': 'ManagedBy', 'Value': 'Terraform'},
    ]
    if job_info.get('repository'):
        tags.append({'Key': 'ghr:repository', 'Value': job_info['repository']})
    if job_info.get('workflow_job_id'):
        tags.append({'Key': 'ghr:workflow_job_id', 'Value': str(job_info['workflow_job_id'])})
    return tags


def launch(job_info: Dict[str, Any]) -> Dict[str, str]:
    """Launch one instance, falling back across types and AZs. Raises ScaleError."""
    active = active_instance_count()
    if active >= MAX_INSTANCES:
        raise ScaleError(f"pool at capacity ({active}/{MAX_INSTANCES})")

    last_error = 'no instance types configured'
    for instance_type in INSTANCE_TYPES:
        subnets = SUBNET_IDS[:]
        random.shuffle(subnets)  # spread across AZs; capacity differs per AZ
        for subnet_id in subnets:
            tags = build_tags(job_info, instance_type)
            try:
                response = ec2.run_instances(
                    LaunchTemplate={'LaunchTemplateName': LAUNCH_TEMPLATE_NAME, 'Version': '$Latest'},
                    InstanceType=instance_type,
                    SubnetId=subnet_id,
                    MinCount=1,
                    MaxCount=1,
                    TagSpecifications=[
                        {'ResourceType': 'instance', 'Tags': tags},
                        {'ResourceType': 'volume', 'Tags': tags},
                    ],
                )
            except ClientError as e:
                code = e.response.get('Error', {}).get('Code', '')
                if code in CAPACITY_ERRORS:
                    logger.info(f"{instance_type} in {subnet_id}: {code}")
                    last_error = f"{instance_type}/{subnet_id}: {code}"
                    continue
                if code in RETRY_ERRORS:
                    raise ScaleError(f"retryable error: {code}")
                raise

            instance_id = response['Instances'][0]['InstanceId']
            logger.info(f"Launched {instance_type} {instance_id} in {subnet_id} ({TARGET_REGION})")
            return {'instance_id': instance_id, 'instance_type': instance_type, 'subnet_id': subnet_id}

    raise ScaleError(f"no capacity in {TARGET_REGION}; last: {last_error}")


def parse_sqs_message(record: Dict[str, Any]) -> Dict[str, Any]:
    try:
        body = json.loads(record['body'])
        return {
            'workflow_job_id': body.get('id'),
            'repository': f"{body.get('repositoryOwner')}/{body.get('repositoryName')}",
        }
    except (json.JSONDecodeError, KeyError) as e:
        logger.error(f"Error parsing SQS message: {e}")
        return {}


def handler(event: Dict[str, Any], context: Any) -> Dict[str, Any]:
    if not LAUNCH_TEMPLATE_NAME:
        raise ValueError("LAUNCH_TEMPLATE_NAME environment variable is required")
    if not SUBNET_IDS:
        raise ValueError("SUBNET_IDS environment variable is required")
    if not INSTANCE_TYPES:
        raise ValueError("INSTANCE_TYPES environment variable is required")

    failures = []
    for record in event.get('Records', []):
        message_id = record.get('messageId', 'unknown')
        job_info = parse_sqs_message(record)
        logger.info(f"Processing job: {job_info}")
        try:
            result = launch(job_info)
            logger.info(f"Message {message_id}: {json.dumps(result)}")
        except ScaleError as e:
            logger.warning(f"Message {message_id} will be retried: {e}")
            failures.append({'itemIdentifier': message_id})
        except Exception as e:  # not retryable; drop the message
            logger.error(f"Message {message_id} failed: {e}")

    return {'batchItemFailures': failures}

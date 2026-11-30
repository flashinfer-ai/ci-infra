#!/bin/bash -e
# Single ephemeral runner for an on-demand pool launched outside the home region
# (RTX PRO 6000 / g7e, see g7e-runners.tf). Nothing scales these instances down,
# so each one ends itself; the launch template sets shutdown behavior to
# terminate, so every power-off below also stops the billing:
#   - after its one job: the runner is registered --ephemeral and the service
#     powers the instance off when run.sh exits,
#   - after ${idle_minutes} min without starting a job (the job it was launched
#     for may have been cancelled or taken by another runner),
#   - after ${max_lifetime_minutes} min no matter what,
#   - if this setup script fails.
# GitHub App credentials are read from SSM in the home region (${ssm_region}).
# Offline ephemeral runners left behind by an idle power-off are removed by the
# repo's daily cleanup-runners workflow.

exec > >(tee /var/log/user-data.log | logger -t user-data -s 2>/dev/console) 2>&1

SSM_REGION="${ssm_region}"
ENVIRONMENT="${environment}"
GITHUB_APP_ID_PARAM="${github_app_id_param}"
GITHUB_APP_KEY_PARAM="${github_app_key_param}"
ORG_NAME="${org_name}"
RUNNER_GROUP="${runner_group}"
LABELS="${labels}"
RUNNER_NAME_PREFIX="${runner_name_prefix}"
RUN_AS="ubuntu"

trap 'echo "ERROR: user data failed at line $LINENO; powering off"; systemctl poweroff' ERR

# Hard lifetime cap, armed first so it holds even if setup hangs.
systemd-run --unit=runner-max-lifetime --on-active=${max_lifetime_minutes}m /bin/systemctl poweroff

INSTANCE_ID=""
for i in {1..30}; do
    IMDS_TOKEN=$(curl -sf -X PUT "http://169.254.169.254/latest/api/token" -H "X-aws-ec2-metadata-token-ttl-seconds: 300" || true)
    if [ -n "$IMDS_TOKEN" ]; then
        INSTANCE_ID=$(curl -sf -H "X-aws-ec2-metadata-token: $IMDS_TOKEN" http://169.254.169.254/latest/meta-data/instance-id || true)
        INSTANCE_REGION=$(curl -sf -H "X-aws-ec2-metadata-token: $IMDS_TOKEN" http://169.254.169.254/latest/meta-data/placement/region || true)
        INSTANCE_TYPE=$(curl -sf -H "X-aws-ec2-metadata-token: $IMDS_TOKEN" http://169.254.169.254/latest/meta-data/instance-type || true)
        [ -n "$INSTANCE_ID" ] && [ -n "$INSTANCE_REGION" ] && break
    fi
    echo "Waiting for IMDS... (attempt $i/30)"
    sleep 2
done
[ -n "$INSTANCE_ID" ] || { echo "ERROR: no instance ID from IMDS"; false; }
echo "=== $ENVIRONMENT ephemeral runner setup: $INSTANCE_ID ($INSTANCE_TYPE) in $INSTANCE_REGION ==="

# Automatic upgrades restart dbus, which kills dockerd's in-flight request to
# systemd for a container's cgroup scope and fails the job.
systemctl stop --no-block apt-daily.timer apt-daily-upgrade.timer \
    unattended-upgrades.service 2>/dev/null || true
systemctl mask apt-daily.timer apt-daily-upgrade.timer \
    apt-daily.service apt-daily-upgrade.service \
    unattended-upgrades.service 2>/dev/null || true
echo 'DPkg::Lock::Timeout "300";' > /etc/apt/apt.conf.d/99-lock-timeout

apt-get -q update
DEBIAN_FRONTEND=noninteractive apt-get install -q -y curl jq unzip rsync

if ! command -v aws > /dev/null; then
    curl -fsSL -o /tmp/awscliv2.zip "https://awscli.amazonaws.com/awscli-exe-linux-$(uname -m).zip"
    unzip -q /tmp/awscliv2.zip -d /tmp && /tmp/aws/install
    rm -rf /tmp/aws /tmp/awscliv2.zip
fi

# Put Docker and the runner work tree on instance-store NVMe when the AMI has
# mounted it; otherwise stay on the (large) root volume.
WORK_BASE=/opt
if mountpoint -q /opt/dlami/nvme; then
    WORK_BASE=/opt/dlami/nvme
    systemctl stop docker containerd 2>/dev/null || true
    for d in docker containerd; do
        mkdir -p "$WORK_BASE/$d"
        if [ -d "/var/lib/$d" ] && [ ! -L "/var/lib/$d" ]; then
            rsync -a "/var/lib/$d/" "$WORK_BASE/$d/" || true
            rm -rf "/var/lib/$d"
        fi
        ln -sfn "$WORK_BASE/$d" "/var/lib/$d"
    done
fi
echo "Work base: $WORK_BASE"

# Same Docker setup as user-data-gpu.sh: NVIDIA as the default runtime.
usermod -aG docker "$RUN_AS"
nvidia-ctk runtime configure --runtime=docker
cat > /etc/docker/daemon.json <<'DOCKER_CONFIG'
{
    "default-runtime": "nvidia",
    "runtimes": {
        "nvidia": {
            "path": "nvidia-container-runtime",
            "runtimeArgs": []
        }
    },
    "max-concurrent-downloads": 3,
    "max-concurrent-uploads": 3,
    "log-driver": "json-file",
    "log-opts": {
        "max-size": "100m",
        "max-file": "3"
    }
}
DOCKER_CONFIG
systemctl enable containerd docker
systemctl restart containerd docker
nvidia-smi || echo "WARNING: nvidia-smi failed"

# --- GitHub registration token via the GitHub App ---
GITHUB_APP_ID=$(aws ssm get-parameter --name "$GITHUB_APP_ID_PARAM" --region "$SSM_REGION" --with-decryption --query 'Parameter.Value' --output text)
GITHUB_APP_KEY=$(aws ssm get-parameter --name "$GITHUB_APP_KEY_PARAM" --region "$SSM_REGION" --with-decryption --query 'Parameter.Value' --output text | base64 -d)

b64url() { base64 -w 0 | tr '+/' '-_' | tr -d '='; }
NOW=$(date +%s)
JWT_HEADER=$(echo -n '{"alg":"RS256","typ":"JWT"}' | b64url)
JWT_PAYLOAD=$(echo -n "{\"iat\":$((NOW - 60)),\"exp\":$((NOW + 540)),\"iss\":\"$GITHUB_APP_ID\"}" | b64url)
JWT_SIG=$(echo -n "$JWT_HEADER.$JWT_PAYLOAD" | openssl dgst -sha256 -sign <(echo "$GITHUB_APP_KEY") | b64url)
JWT="$JWT_HEADER.$JWT_PAYLOAD.$JWT_SIG"
unset GITHUB_APP_KEY

INSTALLATION_ID=$(curl -sf -H "Authorization: Bearer $JWT" -H "Accept: application/vnd.github+json" \
    https://api.github.com/app/installations | jq -r ".[] | select(.account.login==\"$ORG_NAME\") | .id")
ACCESS_TOKEN=$(curl -sf -X POST -H "Authorization: Bearer $JWT" -H "Accept: application/vnd.github+json" \
    "https://api.github.com/app/installations/$INSTALLATION_ID/access_tokens" | jq -r .token)
REG_TOKEN=$(curl -sf -X POST -H "Authorization: token $ACCESS_TOKEN" -H "Accept: application/vnd.github+json" \
    "https://api.github.com/orgs/$ORG_NAME/actions/runners/registration-token" | jq -r .token)
[ -n "$REG_TOKEN" ] && [ "$REG_TOKEN" != "null" ] || { echo "ERROR: no registration token"; false; }

# --- Runner ---
# GitHub refuses registration below a minimum runner version, so track the
# latest release and fall back to a known floor if the API is unreachable.
RUNNER_VERSION=$(curl -sfL https://api.github.com/repos/actions/runner/releases/latest \
    | sed -n 's/.*"tag_name": *"v\([^"]*\)".*/\1/p' | head -1)
RUNNER_VERSION=$${RUNNER_VERSION:-2.329.0}
RUNNER_DIR="$WORK_BASE/actions-runner"
mkdir -p "$RUNNER_DIR"
curl -sfL "https://github.com/actions/runner/releases/download/v$RUNNER_VERSION/actions-runner-linux-x64-$RUNNER_VERSION.tar.gz" \
    | tar xz -C "$RUNNER_DIR"
chown -R "$RUN_AS:$RUN_AS" "$RUNNER_DIR"

RUNNER_NAME="$RUNNER_NAME_PREFIX$INSTANCE_ID"
sudo -u "$RUN_AS" "$RUNNER_DIR/config.sh" --unattended --ephemeral \
    --url "https://github.com/$ORG_NAME" \
    --token "$REG_TOKEN" \
    --name "$RUNNER_NAME" \
    --labels "$LABELS" \
    --runnergroup "$RUNNER_GROUP" \
    --work _work \
    --replace

# The job-started hook marks the instance busy so the idle check leaves it alone.
# Hooks run as $RUN_AS, and a failing hook fails the job, so the marker lives
# in a directory that user owns.
install -d -o "$RUN_AS" -g "$RUN_AS" /run/runner-state
mkdir -p /opt/runner-hooks
cat > /opt/runner-hooks/job-started.sh <<'EOF'
#!/bin/bash
touch /run/runner-state/job-started || true
EOF
chmod 755 /opt/runner-hooks/job-started.sh
echo "ACTIONS_RUNNER_HOOK_JOB_STARTED=/opt/runner-hooks/job-started.sh" >> "$RUNNER_DIR/.env"

# Power off when the runner exits: after its one job, or when stopped below.
cat > /etc/systemd/system/actions-runner.service <<EOF
[Unit]
Description=GitHub Actions ephemeral runner
After=network-online.target docker.service
Wants=docker.service

[Service]
Type=simple
User=$RUN_AS
WorkingDirectory=$RUNNER_DIR
ExecStart=$RUNNER_DIR/run.sh
ExecStopPost=+/bin/systemctl poweroff --no-block
Restart=no
KillMode=process
KillSignal=SIGTERM
TimeoutStopSec=5min

[Install]
WantedBy=multi-user.target
EOF

# Idle check: no job started (and no job worker running) by the deadline means
# the queued job went elsewhere; power off instead of waiting for the cap.
cat > /usr/local/bin/runner-idle-check.sh <<'EOF'
#!/bin/bash
if [ -e /run/runner-state/job-started ] || pgrep -f Runner.Worker > /dev/null; then
    echo "runner busy; idle check passes"
    exit 0
fi
echo "runner idle; powering off"
systemctl poweroff
EOF
chmod 755 /usr/local/bin/runner-idle-check.sh

systemctl daemon-reload
systemctl enable --now actions-runner.service
systemd-run --unit=runner-idle-check --on-active=${idle_minutes}m /usr/local/bin/runner-idle-check.sh

aws ec2 create-tags --region "$INSTANCE_REGION" --resources "$INSTANCE_ID" \
    --tags Key=ghr:runner_name,Value="$RUNNER_NAME"

trap - ERR
echo "=== Ephemeral runner $RUNNER_NAME started at $(date) ==="

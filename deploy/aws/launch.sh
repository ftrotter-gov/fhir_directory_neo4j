#!/usr/bin/env bash
#
# Launch the FHIR Directory Neo4j browser on a single AWS EC2 instance (NPDV-528).
#
# Uses YOUR AWS credentials (whatever `aws sts get-caller-identity` resolves to).
# Creates a security group locked to your current public IP, finds the latest
# Ubuntu 22.04 AMI, and boots an instance that self-installs via deploy/startup.sh.
#
# Standard account (default VPC + public subnet): no extra flags needed.
# Enterprise / CMS-internal account (no default VPC, private subnets only):
#   pass --subnet-id; add --no-public-ip and --iam-instance-profile <SSM-role>
#   to reach the box via SSM Session Manager (see DEPLOY.md "Internal CMS").
#
# Options:
#   --subnet-id ID           launch into this subnet (VPC derived from it);
#                            required when the account has no default VPC
#   --vpc-id ID              VPC to create the security group in (if no --subnet-id)
#   --no-public-ip           do not assign a public IP (private subnet; use SSM)
#   --public-ip              force a public IP (public subnet)
#   --iam-instance-profile N attach this instance profile (e.g. an SSM-enabled role)
#   --data-url URL           tar.gz of NDJSON to auto-import on boot
#   --region --instance-type --disk-gb --allow-cidr --key-name --name --git-ref
#
# Prerequisites: AWS CLI v2 configured (aws configure / SSO), permission to
# create security groups and run EC2 instances.
#
# Teardown: deploy/aws/destroy.sh [--name NAME]
#
set -euo pipefail

NAME="fhir-neo4j"
REGION="${AWS_REGION:-us-east-1}"
INSTANCE_TYPE="r6i.large"      # 2 vCPU / 16 GiB (memory matters for Neo4j)
DISK_GB="50"                   # raise to 200+ for the full NPD download
ALLOW_CIDR=""                  # default: your current public IP /32
KEY_NAME=""                   # optional EC2 key pair for SSH (port 22)
REPO_URL="https://github.com/ftrotter-gov/fhir_directory_neo4j.git"
GIT_REF="main"
DATA_URL=""
SUBNET_ID=""                   # explicit subnet (enterprise / no default VPC); derives the VPC
VPC_ID_OVERRIDE=""             # explicit VPC for the security group (if no --subnet-id)
ASSOCIATE_PUBLIC_IP=""         # "", "true", or "false"; default lets the subnet decide
IAM_PROFILE=""                 # instance profile name (e.g. SSM-enabled role) for private access

usage() { grep '^#' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }
while [ $# -gt 0 ]; do
  case "$1" in
    --name) NAME="$2"; shift 2;;
    --region) REGION="$2"; shift 2;;
    --instance-type) INSTANCE_TYPE="$2"; shift 2;;
    --disk-gb) DISK_GB="$2"; shift 2;;
    --allow-cidr) ALLOW_CIDR="$2"; shift 2;;
    --key-name) KEY_NAME="$2"; shift 2;;
    --repo-url) REPO_URL="$2"; shift 2;;
    --git-ref) GIT_REF="$2"; shift 2;;
    --data-url) DATA_URL="$2"; shift 2;;
    --subnet-id) SUBNET_ID="$2"; shift 2;;
    --vpc-id) VPC_ID_OVERRIDE="$2"; shift 2;;
    --public-ip) ASSOCIATE_PUBLIC_IP="true"; shift;;
    --no-public-ip) ASSOCIATE_PUBLIC_IP="false"; shift;;
    --iam-instance-profile) IAM_PROFILE="$2"; shift 2;;
    -h|--help) usage 0;;
    *) echo "Unknown arg: $1" >&2; usage 1;;
  esac
done

command -v aws >/dev/null || { echo "aws CLI not found" >&2; exit 1; }
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
STARTUP="$SCRIPT_DIR/../startup.sh"
[ -f "$STARTUP" ] || { echo "missing $STARTUP" >&2; exit 1; }

echo "AWS identity: $(aws sts get-caller-identity --query Arn --output text)"
if [ -z "$ALLOW_CIDR" ]; then
  myip="$(curl -fsS https://checkip.amazonaws.com | tr -d '[:space:]')"
  ALLOW_CIDR="${myip}/32"
fi
echo "Region=$REGION  Type=$INSTANCE_TYPE  Disk=${DISK_GB}GB  AllowCIDR=$ALLOW_CIDR"

echo "Resolving latest Ubuntu 22.04 AMI..."
AMI_ID="$(aws ssm get-parameters --region "$REGION" \
  --names /aws/service/canonical/ubuntu/server/22.04/stable/current/amd64/hvm/ebs-gp2/ami-id \
  --query 'Parameters[0].Value' --output text)"
[ -n "$AMI_ID" ] && [ "$AMI_ID" != "None" ] || { echo "AMI lookup failed" >&2; exit 1; }
echo "AMI: $AMI_ID"

if [ -n "$SUBNET_ID" ]; then
  VPC_ID="$(aws ec2 describe-subnets --region "$REGION" --subnet-ids "$SUBNET_ID" \
    --query 'Subnets[0].VpcId' --output text 2>/dev/null)"
  [ -n "$VPC_ID" ] && [ "$VPC_ID" != "None" ] || { echo "subnet $SUBNET_ID not found in $REGION" >&2; exit 1; }
  echo "Using subnet $SUBNET_ID in VPC $VPC_ID"
elif [ -n "$VPC_ID_OVERRIDE" ]; then
  VPC_ID="$VPC_ID_OVERRIDE"
else
  VPC_ID="$(aws ec2 describe-vpcs --region "$REGION" \
    --filters Name=isDefault,Values=true --query 'Vpcs[0].VpcId' --output text)"
  [ "$VPC_ID" != "None" ] || { echo "No default VPC in this account. Enterprise/CMS: pass --subnet-id (see DEPLOY.md 'Internal CMS')." >&2; exit 1; }
fi

SG_NAME="${NAME}-sg-$(date +%s)"
echo "Creating security group $SG_NAME in $VPC_ID"
SG_ID="$(aws ec2 create-security-group --region "$REGION" \
  --group-name "$SG_NAME" --description "FHIR Neo4j browser ($NAME)" \
  --vpc-id "$VPC_ID" --query GroupId --output text)"
aws ec2 authorize-security-group-ingress --region "$REGION" --group-id "$SG_ID" \
  --ip-permissions \
    "IpProtocol=tcp,FromPort=7474,ToPort=7474,IpRanges=[{CidrIp=$ALLOW_CIDR,Description=neo4j-http}]" \
    "IpProtocol=tcp,FromPort=7687,ToPort=7687,IpRanges=[{CidrIp=$ALLOW_CIDR,Description=neo4j-bolt}]" >/dev/null
if [ -n "$KEY_NAME" ]; then
  aws ec2 authorize-security-group-ingress --region "$REGION" --group-id "$SG_ID" \
    --ip-permissions "IpProtocol=tcp,FromPort=22,ToPort=22,IpRanges=[{CidrIp=$ALLOW_CIDR,Description=ssh}]" >/dev/null
fi

# Build user-data: an exports preamble followed by the shared bootstrap script.
USERDATA="$(mktemp)"
{
  echo "#!/usr/bin/env bash"
  echo "export FHIR_REPO_URL=$(printf %q "$REPO_URL")"
  echo "export FHIR_GIT_REF=$(printf %q "$GIT_REF")"
  [ -n "$DATA_URL" ] && echo "export FHIR_DATA_URL=$(printf %q "$DATA_URL")"
  cat "$STARTUP"
} > "$USERDATA"

RUN_ARGS=(--region "$REGION" --image-id "$AMI_ID" --instance-type "$INSTANCE_TYPE"
  --security-group-ids "$SG_ID"
  --block-device-mappings "DeviceName=/dev/sda1,Ebs={VolumeSize=$DISK_GB,VolumeType=gp3}"
  --user-data "file://$USERDATA"
  --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=$NAME},{Key=project,Value=npdv528-fhir-neo4j}]"
  --count 1 --query 'Instances[0].InstanceId' --output text)
[ -n "$KEY_NAME" ] && RUN_ARGS+=(--key-name "$KEY_NAME")
[ -n "$SUBNET_ID" ] && RUN_ARGS+=(--subnet-id "$SUBNET_ID")
[ "$ASSOCIATE_PUBLIC_IP" = "true" ] && RUN_ARGS+=(--associate-public-ip-address)
[ "$ASSOCIATE_PUBLIC_IP" = "false" ] && RUN_ARGS+=(--no-associate-public-ip-address)
[ -n "$IAM_PROFILE" ] && RUN_ARGS+=(--iam-instance-profile "Name=$IAM_PROFILE")
echo "Launching instance..."
INSTANCE_ID="$(aws ec2 run-instances "${RUN_ARGS[@]}")"
rm -f "$USERDATA"
echo "Instance: $INSTANCE_ID — waiting for running state..."
aws ec2 wait instance-running --region "$REGION" --instance-ids "$INSTANCE_ID"
read -r PUBLIC_DNS PRIVATE_IP <<<"$(aws ec2 describe-instances --region "$REGION" --instance-ids "$INSTANCE_ID" \
  --query 'Reservations[0].Instances[0].[PublicDnsName,PrivateIpAddress]' --output text)"

STATE_DIR="$SCRIPT_DIR/.state"; mkdir -p "$STATE_DIR"
cat > "$STATE_DIR/$NAME" <<STATE
REGION=$REGION
INSTANCE_ID=$INSTANCE_ID
SG_ID=$SG_ID
STATE

echo
echo "================= deployed ================="
echo "Name:        $NAME"
echo "Instance:    $INSTANCE_ID   ($INSTANCE_TYPE, ${DISK_GB}GB)"
if [ -n "$PUBLIC_DNS" ] && [ "$PUBLIC_DNS" != "None" ]; then
  cat <<DONE
Public DNS:  $PUBLIC_DNS
Neo4j Browser (ready in ~3-6 min while it self-installs):
   http://$PUBLIC_DNS:7474    (restricted to $ALLOW_CIDR)
   user: neo4j
Password:  generated on the box. Retrieve with SSH (needs --key-name):
   ssh ubuntu@$PUBLIC_DNS 'sudo grep ^NEO4J_PASSWORD= /opt/fhir_directory_neo4j/.env'
   (or EC2 Instance Connect / SSM Session Manager)
DONE
else
  cat <<DONE
Private IP:  $PRIVATE_IP   (no public IP — enterprise/private subnet)
Reach it via SSM Session Manager (needs an SSM-enabled instance profile, e.g.
--iam-instance-profile, plus SSM access to the VPC):
   aws ssm start-session --target $INSTANCE_ID --region $REGION
   # then, for the browser, port-forward 7474/7687 to your laptop:
   aws ssm start-session --target $INSTANCE_ID --region $REGION \\
     --document-name AWS-StartPortForwardingSession \\
     --parameters '{"portNumber":["7474"],"localPortNumber":["7474"]}'
   # password: sudo grep ^NEO4J_PASSWORD= /opt/fhir_directory_neo4j/.env
DONE
fi
cat <<DONE
Bootstrap log on the box: /var/log/fhir-neo4j-deploy.log
Tear down:  deploy/aws/destroy.sh --name $NAME
============================================
DONE

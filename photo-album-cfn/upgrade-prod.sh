#!/usr/bin/env bash
# Upgrade the production photo-album stack to the given s3-photo-album commit.
# Run in CloudShell of account 894668260168:
#   EXTRA_PHOTO_BUCKETS=<extra-bucket-1>[,<extra-bucket-2>] bash upgrade-prod.sh
# Changes ONLY the CloudFormation stack:
#   - Lambda runtimes nodejs20.x -> nodejs24.x (3 in the parent stack, 2 in nested stacks)
#   - UserPool MFA OFF -> OPTIONAL (TOTP only). Self sign-up stays closed.
#   - New parameter ExtraPhotoBucketNames, so the extra bucket is part of the stack instead of a manual edit
# It does NOT upload index.html: the live PIN page and the site are untouched.
# Safety: stops before executing if anything would be removed or replaced, and checks afterwards that
# the Viewer/Editor roles still reach every bucket they reached before (restores them if not).
set -euo pipefail
export AWS_REGION="${AWS_REGION_OVERRIDE:-ap-east-2}" AWS_PAGER=""
ACCOUNT="${ACCOUNT_OVERRIDE:-894668260168}"
STACK="${STACK_OVERRIDE:-photo-album}"
TB="${TEMPLATE_BUCKET_OVERRIDE:-photo-album-templates-ap-east-2}"
REF="${REF:-s3-photo-album}"
EXTRA="${EXTRA_PHOTO_BUCKETS:-}"
CS="upgrade-$(date +%Y%m%d%H%M%S)"
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT; cd "$W"
NESTED="rotate thumbnail burst-detector video-thumbnail"
q() { aws cloudformation describe-stack-resource --stack-name "$STACK" --logical-resource-id "$1" --query StackResourceDetail.PhysicalResourceId --output text; }
row() { awk '{printf "  %-8s %-28s %-36s %s\n", $1, $2, $3, $4}'; }

echo "== 1/8 account and stack"
[ "$(aws sts get-caller-identity --query Account --output text)" = "$ACCOUNT" ] || { echo "STOP: wrong account"; exit 1; }
aws cloudformation describe-stacks --stack-name "$STACK" --query 'Stacks[0].StackStatus' --output text | grep -qE '_COMPLETE$' || { echo "STOP: stack not in a *_COMPLETE state"; exit 1; }
echo "  account $ACCOUNT, region $AWS_REGION, stack $STACK, extra buckets: ${EXTRA:-(none)}"

echo "== 2/8 download templates ($REF)"
B="https://raw.githubusercontent.com/juntinyeh-worker/agent-outbound/$REF/photo-album-cfn"
curl -fsSL "$B/photo-album-cfn.yaml" -o parent.yaml
for f in $NESTED; do curl -fsSL "$B/stacks/$f-cfn.yaml" -o "$f-cfn.yaml"; done
grep -q 'ExtraPhotoBucketNames' parent.yaml || { echo "STOP: downloaded template has no ExtraPhotoBucketNames"; exit 1; }
! grep -q 'nodejs20' parent.yaml thumbnail-cfn.yaml video-thumbnail-cfn.yaml || { echo "STOP: template still uses nodejs20"; exit 1; }

echo "== 3/8 record role permissions before"
VR=$(q ViewerRole); ER=$(q EditorRole)
pol() { aws iam get-role-policy --role-name "$1" --policy-name BucketAccess --query PolicyDocument --output json 2>/dev/null || echo "{}"; }
for r in "$VR" "$ER"; do pol "$r" > "$r.before.json"; done
grep -q s3 "$VR.before.json" || { echo "STOP: Viewer role has no BucketAccess policy now; fix that first"; exit 1; }
buckets() { grep -oE 'arn:aws:s3:::[^/"]+' "$1" | sort -u | sed 's#arn:aws:s3:::##'; }
for b in $(buckets "$VR.before.json"); do
  case ",$(aws cloudformation describe-stacks --stack-name "$STACK" --query "Stacks[0].Parameters[?ParameterKey=='PhotoBucketName'].ParameterValue|[0]" --output text),$EXTRA," in
    *",$b,"*) ;; *) echo "STOP: role reaches bucket '$b' which is neither PhotoBucketName nor in EXTRA_PHOTO_BUCKETS. Add it to EXTRA_PHOTO_BUCKETS."; exit 1;;
  esac
done
echo "  viewer and editor reach: $(buckets "$VR.before.json" | tr '\n' ' ')"

echo "== 4/8 back up current templates to s3://$TB/backup/$CS/"
aws cloudformation get-template --stack-name "$STACK" --query TemplateBody --output text > old-parent.yaml
aws s3 cp --quiet old-parent.yaml "s3://$TB/backup/$CS/photo-album-cfn.yaml"
for f in $NESTED; do aws s3 cp --quiet "s3://$TB/stacks/v2/$f-cfn.yaml" "s3://$TB/backup/$CS/$f-cfn.yaml"; done
for r in "$VR" "$ER"; do aws s3 cp --quiet "$r.before.json" "s3://$TB/backup/$CS/$r.BucketAccess.json"; done

echo "== 5/8 upload new nested templates to s3://$TB/stacks/v2/"
for f in $NESTED; do aws s3 cp --quiet "$f-cfn.yaml" "s3://$TB/stacks/v2/$f-cfn.yaml"; done

echo "== 6/8 change set $CS"
aws cloudformation create-change-set --stack-name "$STACK" --change-set-name "$CS" --template-body file://parent.yaml \
  --parameters ParameterKey=PhotoBucketName,UsePreviousValue=true ParameterKey=AdminEmail,UsePreviousValue=true \
               ParameterKey=CreatePhotoBucket,UsePreviousValue=true ParameterKey=TemplateBucket,UsePreviousValue=true \
               "ParameterKey=ExtraPhotoBucketNames,ParameterValue=$EXTRA" \
  --capabilities CAPABILITY_IAM CAPABILITY_NAMED_IAM CAPABILITY_AUTO_EXPAND --include-nested-stacks >/dev/null
if ! aws cloudformation wait change-set-create-complete --stack-name "$STACK" --change-set-name "$CS" 2>/dev/null; then
  WHY=$(aws cloudformation describe-change-set --stack-name "$STACK" --change-set-name "$CS" --query StatusReason --output text)
  aws cloudformation delete-change-set --stack-name "$STACK" --change-set-name "$CS"
  case "$WHY" in *"didn't contain changes"*) echo "  already up to date, nothing to do"; exit 0;; esac
  echo "STOP: change set failed: $WHY"; exit 1
fi
ID=$(aws cloudformation describe-change-set --stack-name "$STACK" --change-set-name "$CS" --query ChangeSetId --output text)
ALL=$(aws cloudformation describe-change-set --change-set-name "$ID" --query 'Changes[].ResourceChange.[Action,LogicalResourceId,ResourceType,Replacement]' --output text)
for n in $(aws cloudformation describe-change-set --change-set-name "$ID" --query 'Changes[?ResourceChange.ChangeSetId!=null].ResourceChange.ChangeSetId' --output text); do
  ALL="$ALL"$'\n'"$(aws cloudformation describe-change-set --change-set-name "$n" --query 'Changes[].ResourceChange.[Action,LogicalResourceId,ResourceType,Replacement]' --output text)"
done
echo "$ALL" | row
if echo "$ALL" | awk '$1=="Remove" || $4=="True"' | grep -q .; then
  echo "STOP: a resource would be removed or replaced. Change set $CS kept for review; nothing executed."; exit 1
fi

echo "== 7/8 execute"
aws cloudformation execute-change-set --stack-name "$STACK" --change-set-name "$CS"
aws cloudformation wait stack-update-complete --stack-name "$STACK"
echo "  stack: $(aws cloudformation describe-stacks --stack-name "$STACK" --query 'Stacks[0].StackStatus' --output text)"

echo "== 8/8 verify"
for r in "$VR" "$ER"; do
  pol "$r" > "$r.after.json"
  missing=$(comm -23 <(buckets "$r.before.json") <(buckets "$r.after.json") | tr '\n' ' ')
  if [ -n "$missing" ]; then
    echo "  WARNING: $r lost access to: $missing -> restoring the saved policy"
    aws iam put-role-policy --role-name "$r" --policy-name BucketAccess --policy-document "file://$r.before.json"
    pol "$r" > "$r.after.json"
  fi
  echo "  $r reaches: $(buckets "$r.after.json" | tr '\n' ' ')"
done
for s in "$STACK" $(aws cloudformation list-stack-resources --stack-name "$STACK" --query 'StackResourceSummaries[?ResourceType==`AWS::CloudFormation::Stack`].PhysicalResourceId' --output text); do
  for f in $(aws cloudformation list-stack-resources --stack-name "$s" --query 'StackResourceSummaries[?ResourceType==`AWS::Lambda::Function`].PhysicalResourceId' --output text); do
    echo "  lambda $f $(aws lambda get-function-configuration --function-name "$f" --query Runtime --output text)"; done; done
P=$(q UserPool)
echo "  pool $P mfa=$(aws cognito-idp get-user-pool-mfa-config --user-pool-id "$P" --query MfaConfiguration --output text) admin-only=$(aws cognito-idp describe-user-pool --user-pool-id "$P" --query UserPool.AdminCreateUserConfig.AllowAdminCreateUserOnly --output text) users=$(aws cognito-idp describe-user-pool --user-pool-id "$P" --query UserPool.EstimatedNumberOfUsers --output text)"
echo "DONE. Backups: s3://$TB/backup/$CS/"

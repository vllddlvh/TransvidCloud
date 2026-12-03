<#
.SYNOPSIS
  Quy trình hủy toàn bộ hạ tầng AWS của TransVidCloud để tránh phát sinh chi phí.

.DESCRIPTION
  Script thực hiện tuần tự các bước teardown an toàn cho môi trường dev/demo:
    [Bước 0] Kiểm tra công cụ (aws, terraform), xác thực AWS và xác nhận thao tác.
    [Bước 1] Hạ tải an toàn Worker ASG (drain best-effort, gỡ scale-in protection, về 0) và dừng EC2 API.
    [Bước 2] Làm rỗng 3 S3 buckets (input, output, frontend) để tránh lỗi BucketNotEmpty.
    [Bước 3] Xóa toàn bộ image trong 2 ECR repositories (tvc-backend, tvc-worker) để tránh lỗi RepositoryNotEmpty.
    [Bước 4] Chạy terraform init & terraform destroy (tự retry nếu ACM chưa kịp nhả khỏi CloudFront).
    [Bước 5] (Tùy chọn) Xóa SSM parameters (-PurgeSsm) và S3 Terraform state bucket (-DeleteStateBucket).
    [Bước 6] Hậu kiểm tài nguyên còn sót (EC2, EBS available, EIP, NAT Gateway, S3, ECR, CloudFront) và nhắc việc thủ công.

.EXAMPLE
  # Kiểm tra trước những tài nguyên đang tồn tại (không xóa gì)
  ./scripts/teardown-aws.ps1 -DryRun

.EXAMPLE
  # Xóa toàn bộ hạ tầng dev (giữ lại SSM và S3 state bucket)
  ./scripts/teardown-aws.ps1 -Profile tvc-dev

.EXAMPLE
  # Xóa sạch cả hạ tầng dev, tham số SSM (/tvc/dev/*) và S3 Terraform state bucket
  ./scripts/teardown-aws.ps1 -Profile tvc-dev -PurgeSsm -DeleteStateBucket

.EXAMPLE
  # Chạy bằng file CSV Access Key và bỏ qua prompt xác nhận
  ./scripts/teardown-aws.ps1 -CredentialCsv ./tvc-dev_accessKeys.csv -PurgeSsm -AutoApprove
#>

param(
  [ValidateSet('dev', 'demo')]
  [string]$Environment = 'dev',

  [string]$Profile = 'tvc-dev',

  [string]$CredentialCsv = '',

  [string]$Region = 'ap-southeast-1',

  [switch]$PurgeSsm,

  [switch]$DeleteStateBucket,

  [switch]$AutoApprove,

  [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
$env:AWS_DEFAULT_REGION = $Region
$env:AWS_PAGER = ''

# ----------------- CẤU HÌNH CREDENTIAL CHO CẢ AWS CLI & TERRAFORM -----------------
if ($CredentialCsv) {
  if (-not (Test-Path -LiteralPath $CredentialCsv)) {
    throw "Không tìm thấy file credential CSV: $CredentialCsv"
  }
  $credentialRow = @(Import-Csv -LiteralPath $CredentialCsv)[0]
  $env:AWS_ACCESS_KEY_ID = $credentialRow.'Access key ID'
  $env:AWS_SECRET_ACCESS_KEY = $credentialRow.'Secret access key'
  Remove-Item Env:AWS_PROFILE -ErrorAction SilentlyContinue
} elseif ($Profile) {
  # Đặt AWS_PROFILE để cả aws CLI lẫn terraform destroy dùng chung một profile
  $env:AWS_PROFILE = $Profile
}

# ----------------- HÀM TIỆN ÍCH -----------------
function Write-Step {
  param([string]$Title)
  Write-Host ""
  Write-Host "==================================================================" -ForegroundColor Cyan
  Write-Host " $Title" -ForegroundColor Cyan
  Write-Host "==================================================================" -ForegroundColor Cyan
}

function Write-Note {
  param([string]$Message)
  Write-Host "  [NOTE] $Message" -ForegroundColor DarkYellow
}

function Get-AwsProfileArgs {
  if (-not $env:AWS_ACCESS_KEY_ID -and $Profile) {
    return @('--profile', $Profile)
  }
  return @()
}

function Invoke-AwsJson {
  param(
    [string[]]$Arguments,
    [switch]$IgnoreError
  )
  $profileArgs = Get-AwsProfileArgs
  $prevEap = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    if ($IgnoreError) {
      $raw = & aws @Arguments @profileArgs --region $Region --output json 2>$null
    } else {
      $raw = & aws @Arguments @profileArgs --region $Region --output json
    }
    $exitCode = $LASTEXITCODE
  } finally {
    $ErrorActionPreference = $prevEap
  }

  if ($exitCode -ne 0) {
    if ($IgnoreError) { return $null }
    throw "AWS CLI thất bại (exit=$exitCode): aws $($Arguments -join ' ')"
  }
  if (-not $raw) { return $null }
  $joined = ($raw -join "`n").Trim()
  if (-not $joined) { return $null }
  return ($joined | ConvertFrom-Json)
}

function Test-AwsSuccess {
  param([string[]]$Arguments)
  $profileArgs = Get-AwsProfileArgs
  $prevEap = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    $null = & aws @Arguments @profileArgs --region $Region 2>$null
    return ($LASTEXITCODE -eq 0)
  } finally {
    $ErrorActionPreference = $prevEap
  }
}

function Invoke-AwsText {
  param([string[]]$Arguments)
  $profileArgs = Get-AwsProfileArgs
  $raw = & aws @Arguments @profileArgs --region $Region --output text
  if ($LASTEXITCODE -ne 0) {
    throw "AWS CLI thất bại: aws $($Arguments -join ' ')"
  }
  return (($raw -join "`n").Trim())
}

function Clear-S3Bucket {
  param([string]$BucketName)

  if (-not (Test-AwsSuccess -Arguments @('s3api', 'head-bucket', '--bucket', $BucketName))) {
    Write-Host "  -> Bucket '$BucketName' không tồn tại, bỏ qua." -ForegroundColor DarkGray
    return
  }

  if ($DryRun) {
    Write-Host "  [DRY-RUN] Sẽ làm rỗng S3 bucket: $BucketName" -ForegroundColor Yellow
    return
  }

  Write-Host "  -> Đang xóa objects hiện hành trong s3://$BucketName ..." -ForegroundColor Yellow
  $profileArgs = Get-AwsProfileArgs
  & aws s3 rm "s3://$BucketName" --recursive @profileArgs --region $Region
  if ($LASTEXITCODE -ne 0) {
    throw "Không thể xóa object trong s3://$BucketName"
  }

  # Xử lý thêm object versions và delete markers (cần thiết nếu bucket có bật Versioning)
  $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
  $keyMarker = $null
  $versionIdMarker = $null

  do {
    $listArgs = @('s3api', 'list-object-versions', '--bucket', $BucketName, '--max-keys', '1000')
    if ($keyMarker) { $listArgs += @('--key-marker', $keyMarker) }
    if ($versionIdMarker) { $listArgs += @('--version-id-marker', $versionIdMarker) }

    $resp = Invoke-AwsJson -Arguments $listArgs
    $itemsToDelete = @()

    if ($resp -and $resp.Versions) {
      foreach ($v in @($resp.Versions)) {
        $itemsToDelete += @{ Key = $v.Key; VersionId = $v.VersionId }
      }
    }
    if ($resp -and $resp.DeleteMarkers) {
      foreach ($m in @($resp.DeleteMarkers)) {
        $itemsToDelete += @{ Key = $m.Key; VersionId = $m.VersionId }
      }
    }

    if ($itemsToDelete.Count -gt 0) {
      Write-Host "  -> Đang xóa $($itemsToDelete.Count) object versions / delete markers trong '$BucketName'..." -ForegroundColor Yellow
      $payload = @{ Objects = $itemsToDelete; Quiet = $true } | ConvertTo-Json -Depth 4 -Compress
      $tempFile = [System.IO.Path]::GetTempFileName()
      try {
        [System.IO.File]::WriteAllText($tempFile, $payload, $utf8NoBom)
        $fileUri = 'file://' + $tempFile.Replace('\', '/')
        $null = Invoke-AwsJson -Arguments @('s3api', 'delete-objects', '--bucket', $BucketName, '--delete', $fileUri)
      } finally {
        Remove-Item -LiteralPath $tempFile -Force -ErrorAction SilentlyContinue
      }
    }

    $isTruncated = ($resp -and $resp.IsTruncated -eq $true)
    $keyMarker = if ($isTruncated) { $resp.NextKeyMarker } else { $null }
    $versionIdMarker = if ($isTruncated) { $resp.NextVersionIdMarker } else { $null }
  } while ($isTruncated)

  Write-Host "  -> Đã làm rỗng s3://$BucketName." -ForegroundColor Green
}

function Clear-EcrRepository {
  param([string]$RepoName)

  $exists = Invoke-AwsJson -Arguments @('ecr', 'describe-repositories', '--repository-names', $RepoName) -IgnoreError
  if (-not $exists) {
    Write-Host "  -> ECR repo '$RepoName' không tồn tại, bỏ qua." -ForegroundColor DarkGray
    return
  }

  $listResp = Invoke-AwsJson -Arguments @('ecr', 'list-images', '--repository-name', $RepoName)
  $digests = @()
  if ($listResp -and $listResp.imageIds) {
    $digests = @($listResp.imageIds | ForEach-Object { $_.imageDigest } | Where-Object { $_ } | Select-Object -Unique)
  }

  if ($digests.Count -eq 0) {
    Write-Host "  -> ECR repo '$RepoName' đã trống." -ForegroundColor Green
    return
  }

  if ($DryRun) {
    Write-Host "  [DRY-RUN] Sẽ xóa $($digests.Count) image(s) trong ECR repo '$RepoName'" -ForegroundColor Yellow
    return
  }

  # ECR batch-delete-image giới hạn tối đa 100 imageIds mỗi lần gọi
  for ($i = 0; $i -lt $digests.Count; $i += 100) {
    $end = [Math]::Min($i + 99, $digests.Count - 1)
    $batchArgs = @($digests[$i..$end] | ForEach-Object { "imageDigest=$_" })
    $null = Invoke-AwsJson -Arguments (@('ecr', 'batch-delete-image', '--repository-name', $RepoName, '--image-ids') + $batchArgs)
  }

  Write-Host "  -> Đã xóa $($digests.Count) image(s) trong ECR repo '$RepoName'." -ForegroundColor Green
}

# ==============================================================================
# BƯỚC 0: KIỂM TRA ĐIỀU KIỆN TIÊN QUYẾT & XÁC NHẬN
# ==============================================================================
Write-Step "[Bước 0/6] Kiểm tra công cụ, danh tính AWS và phạm vi xóa"
Write-Note "Kiểm tra aws CLI, terraform CLI, thư mục envs/$Environment và tài khoản AWS đích."

foreach ($cmd in @('aws', 'terraform')) {
  if (-not (Get-Command $cmd -ErrorAction SilentlyContinue)) {
    throw "Thiếu công cụ '$cmd' trong PATH. Hãy cài đặt trước khi chạy script."
  }
}

$repoRoot = Split-Path -Parent $PSScriptRoot
$tfEnvDir = Join-Path $repoRoot "infra\terraform\envs\$Environment"
if (-not (Test-Path -LiteralPath $tfEnvDir)) {
  throw "Không tìm thấy thư mục Terraform môi trường: $tfEnvDir"
}

$tfFiles = @(Get-ChildItem -LiteralPath $tfEnvDir -Filter '*.tf' -File)
if ($tfFiles.Count -eq 0) {
  throw "Thư mục $tfEnvDir chưa có cấu hình Terraform (*.tf) để hủy."
}

$caller = Invoke-AwsJson -Arguments @('sts', 'get-caller-identity')
$accountId = $caller.Account
Write-Host "  Account ID : $accountId" -ForegroundColor White
Write-Host "  Caller ARN : $($caller.Arn)" -ForegroundColor White
Write-Host "  Environment: $Environment ($Region)" -ForegroundColor White
Write-Host "  Terraform  : $tfEnvDir" -ForegroundColor White
if ($DryRun) {
  Write-Host "  Mode       : DRY-RUN (chỉ kiểm tra, KHÔNG xóa tài nguyên)" -ForegroundColor Yellow
}

$inputBucket    = "tvc-$Environment-input-$accountId"
$outputBucket   = "tvc-$Environment-output-$accountId"
$frontendBucket = "tvc-$Environment-frontend-$accountId"
$stateBucket    = "tvc-terraform-state-$accountId"
$asgName        = "tvc-$Environment-worker-asg"
$apiTagName     = "tvc-$Environment-api"
$ecrRepos       = @('tvc-backend', 'tvc-worker')

if (-not $DryRun -and -not $AutoApprove) {
  Write-Host ""
  Write-Host "CẢNH BÁO: Thao tác này sẽ XÓA VĨNH VIỄN toàn bộ hạ tầng AWS môi trường '$Environment':" -ForegroundColor Red
  Write-Host "  - S3 Buckets (xóa sạch dữ liệu): $inputBucket, $outputBucket, $frontendBucket" -ForegroundColor Red
  Write-Host "  - ECR Repos (xóa sạch images)  : $($ecrRepos -join ', ')" -ForegroundColor Red
  Write-Host "  - Toàn bộ Terraform stack      : EC2 API, Worker ASG, VPC, SQS/DLQ, DynamoDB, IAM, CloudFront, ACM, Logs/Alarms" -ForegroundColor Red
  if ($PurgeSsm) {
    Write-Host "  - SSM Parameters               : /tvc/$Environment/*" -ForegroundColor Red
  }
  if ($DeleteStateBucket) {
    Write-Host "  - Terraform State Bucket       : $stateBucket (XÓA CẢ LỊCH SỬ STATE!)" -ForegroundColor Red
  }

  $expectedConfirm = "DELETE-$Environment"
  $userConfirm = Read-Host "Nhập '$expectedConfirm' để tiếp tục (bất kỳ giá trị khác sẽ hủy)"
  if ($userConfirm -cne $expectedConfirm) {
    Write-Host "Đã hủy thao tác. Không có tài nguyên nào bị thay đổi." -ForegroundColor Yellow
    return
  }
}

# ==============================================================================
# BƯỚC 1: HẠ TẢI COMPUTE AN TOÀN (WORKER ASG & EC2 API)
# ==============================================================================
Write-Step "[Bước 1/6] Hạ tải an toàn Worker ASG và EC2 API"
Write-Note "Gỡ scale-in protection trên Worker ASG để tránh Terraform bị kẹt khi terminate instance, đưa ASG về 0 và dừng API nếu đang chạy."

$asgResp = Invoke-AwsJson -Arguments @('autoscaling', 'describe-auto-scaling-groups', '--auto-scaling-group-names', $asgName)
$asg = @($asgResp.AutoScalingGroups)[0]

if ($asg) {
  $asgInstances = @($asg.Instances)
  Write-Host "  -> ASG '$asgName': Min=$($asg.MinSize), Desired=$($asg.DesiredCapacity), Max=$($asg.MaxSize), Instances=$($asgInstances.Count)"

  if (-not $DryRun) {
    foreach ($inst in $asgInstances) {
      if ($inst.ProtectedFromScaleIn -eq $true -and $inst.LifecycleState -eq 'InService') {
        Write-Host "  -> Thử dừng graceful container tvc-worker trên $($inst.InstanceId) qua SSM (best-effort)..." -ForegroundColor Yellow
        $ssmCmd = Invoke-AwsJson -Arguments @(
          'ssm', 'send-command',
          '--instance-ids', $inst.InstanceId,
          '--document-name', 'AWS-RunShellScript',
          '--parameters', 'commands=["if docker inspect tvc-worker >/dev/null 2>&1; then docker stop -t 30 tvc-worker; fi"]'
        ) -IgnoreError
        if ($ssmCmd -and $ssmCmd.Command.CommandId) {
          for ($w = 0; $w -lt 20; $w++) {
            Start-Sleep -Seconds 2
            $invResp = Invoke-AwsJson -Arguments @('ssm', 'list-command-invocations', '--command-id', $ssmCmd.Command.CommandId) -IgnoreError
            $inv = @($invResp.CommandInvocations)[0]
            if ($inv -and $inv.Status -in @('Success', 'Failed', 'Cancelled', 'TimedOut')) { break }
          }
        }
        Write-Host "  -> Gỡ scale-in protection cho $($inst.InstanceId)..." -ForegroundColor Yellow
        $null = Invoke-AwsJson -Arguments @(
          'autoscaling', 'set-instance-protection',
          '--auto-scaling-group-name', $asgName,
          '--instance-ids', $inst.InstanceId,
          '--no-protected-from-scale-in'
        ) -IgnoreError
      }
    }

    if ($asg.MinSize -ne 0 -or $asg.DesiredCapacity -ne 0) {
      Write-Host "  -> Đưa ASG '$asgName' về min=0, desired=0..." -ForegroundColor Yellow
      $null = Invoke-AwsJson -Arguments @(
        'autoscaling', 'update-auto-scaling-group',
        '--auto-scaling-group-name', $asgName,
        '--min-size', '0',
        '--desired-capacity', '0'
      )
    }
  }
} else {
  Write-Host "  -> ASG '$asgName' không tồn tại, bỏ qua." -ForegroundColor DarkGray
}

$apiResp = Invoke-AwsJson -Arguments @(
  'ec2', 'describe-instances',
  '--filters', "Name=tag:Name,Values=$apiTagName", 'Name=instance-state-name,Values=pending,running,stopping,stopped'
)
$apiInstances = @($apiResp.Reservations | ForEach-Object { $_.Instances })
if ($apiInstances.Count -gt 0) {
  foreach ($apiInst in $apiInstances) {
    Write-Host "  -> EC2 API $($apiInst.InstanceId) đang ở trạng thái: $($apiInst.State.Name)"
    if (-not $DryRun -and $apiInst.State.Name -eq 'running') {
      Write-Host "  -> Đang stop EC2 API $($apiInst.InstanceId) trước khi destroy..." -ForegroundColor Yellow
      $null = Invoke-AwsJson -Arguments @('ec2', 'stop-instances', '--instance-ids', $apiInst.InstanceId)
    }
  }
} else {
  Write-Host "  -> Không có EC2 API '$apiTagName' đang tồn tại." -ForegroundColor DarkGray
}

# ==============================================================================
# BƯỚC 2: LÀM RỖNG 3 S3 BUCKETS
# ==============================================================================
Write-Step "[Bước 2/6] Làm rỗng 3 S3 buckets ($Environment)"
Write-Note "Terraform cấu hình bucket không bật force_destroy, nên phải xóa sạch object/versions trước khi chạy terraform destroy."

foreach ($bucket in @($inputBucket, $outputBucket, $frontendBucket)) {
  Clear-S3Bucket -BucketName $bucket
}

# ==============================================================================
# BƯỚC 3: XÓA TOÀN BỘ DOCKER IMAGES TRONG ECR
# ==============================================================================
Write-Step "[Bước 3/6] Làm rỗng 2 ECR repositories (tvc-backend, tvc-worker)"
Write-Note "ECR repositories không bật force_delete, nên phải xóa hết image digests trước khi Terraform xóa repo."

foreach ($repo in $ecrRepos) {
  Clear-EcrRepository -RepoName $repo
}

# ==============================================================================
# BƯỚC 4: CHẠY TERRAFORM DESTROY
# ==============================================================================
Write-Step "[Bước 4/6] Hủy toàn bộ hạ tầng bằng Terraform (envs/$Environment)"
Write-Note "Sẽ xóa VPC, Subnet, IGW, S3 Endpoint, SG, S3 buckets, SQS/DLQ, DynamoDB, IAM, EC2/ASG, ECR, CloudFront, ACM, CloudWatch Logs/Alarms, SNS."

if ($DryRun) {
  Write-Host "  [DRY-RUN] Bỏ qua terraform init & terraform destroy tại $tfEnvDir" -ForegroundColor Yellow
} else {
  Push-Location $tfEnvDir
  try {
    & terraform init -input=false
    if ($LASTEXITCODE -ne 0) {
      throw "terraform init thất bại."
    }

    $maxAttempts = 2
    $destroyed = $false
    for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
      Write-Host "  -> Chạy terraform destroy (lần $attempt/$maxAttempts)..." -ForegroundColor Yellow
      & terraform destroy -auto-approve -input=false
      if ($LASTEXITCODE -eq 0) {
        $destroyed = $true
        break
      }
      if ($attempt -lt $maxAttempts) {
        Write-Note "terraform destroy lần $attempt lỗi (thường do ACM hoặc ENI/CloudFront cần thêm vài chục giây để nhả liên kết). Chờ 30 giây rồi thử lại..."
        Start-Sleep -Seconds 30
      }
    }
    if (-not $destroyed) {
      throw "terraform destroy thất bại sau $maxAttempts lần thử. Kiểm tra thông báo lỗi ở trên (thường do biến trong terraform.tfvars hoặc tài nguyên phụ thuộc chưa giải phóng)."
    }
  } finally {
    Pop-Location
  }
}

# ==============================================================================
# BƯỚC 5: DỌN TÀI NGUYÊN TẠO NGOÀI TERRAFORM (SSM & STATE BUCKET)
# ==============================================================================
Write-Step "[Bước 5/6] Dọn tài nguyên ngoài Terraform (SSM Parameters & S3 State Bucket)"
Write-Note "Các secret/tag trong /tvc/$Environment/* và bucket S3 lưu Terraform remote state nằm ngoài vòng đời terraform destroy."

if ($PurgeSsm) {
  $ssmPath = "/tvc/$Environment"
  $paramsResp = Invoke-AwsJson -Arguments @('ssm', 'get-parameters-by-path', '--path', $ssmPath, '--recursive')
  $paramNames = @()
  if ($paramsResp -and $paramsResp.Parameters) {
    $paramNames = @($paramsResp.Parameters | ForEach-Object { $_.Name })
  }

  if ($paramNames.Count -eq 0) {
    Write-Host "  -> Không có SSM parameter nào dưới '$ssmPath'." -ForegroundColor DarkGray
  } elseif ($DryRun) {
    Write-Host "  [DRY-RUN] Sẽ xóa $($paramNames.Count) SSM parameter(s): $($paramNames -join ', ')" -ForegroundColor Yellow
  } else {
    # SSM delete-parameters tối đa 10 tên/lần
    for ($i = 0; $i -lt $paramNames.Count; $i += 10) {
      $end = [Math]::Min($i + 9, $paramNames.Count - 1)
      $batch = @($paramNames[$i..$end])
      $null = Invoke-AwsJson -Arguments (@('ssm', 'delete-parameters', '--names') + $batch)
    }
    Write-Host "  -> Đã xóa $($paramNames.Count) SSM parameter(s) dưới '$ssmPath'." -ForegroundColor Green
  }
} else {
  Write-Note "Bỏ qua xóa SSM parameters (/tvc/$Environment/*). Truyền thêm -PurgeSsm nếu muốn xóa sạch các token/tag này."
}

if ($DeleteStateBucket) {
  Clear-S3Bucket -BucketName $stateBucket
  if (-not $DryRun -and (Test-AwsSuccess -Arguments @('s3api', 'head-bucket', '--bucket', $stateBucket))) {
    Write-Host "  -> Đang xóa S3 State Bucket '$stateBucket'..." -ForegroundColor Yellow
    $null = Invoke-AwsJson -Arguments @('s3api', 'delete-bucket', '--bucket', $stateBucket)
    Write-Host "  -> Đã xóa '$stateBucket'." -ForegroundColor Green
  }
} else {
  Write-Note "Giữ lại S3 State Bucket '$stateBucket'. Truyền thêm -DeleteStateBucket nếu muốn xóa luôn lịch sử Terraform state."
}

# ==============================================================================
# BƯỚC 6: HẬU KIỂM CHỐNG PHÁT SINH PHÍ NGẦM (FINOPS AUDIT)
# ==============================================================================
Write-Step "[Bước 6/6] Hậu kiểm tài nguyên còn sót (FinOps Audit)"
Write-Note "Kiểm tra nhanh các nguồn hay phát sinh phí ngầm sau khi hủy hạ tầng."

$remainingEc2 = Invoke-AwsJson -Arguments @(
  'ec2', 'describe-instances',
  '--filters', "Name=tag:Project,Values=TransVidCloud", 'Name=instance-state-name,Values=pending,running,stopping,stopped'
)
$ec2List = @($remainingEc2.Reservations | ForEach-Object { $_.Instances })

$unattachedEbs = Invoke-AwsJson -Arguments @('ec2', 'describe-volumes', '--filters', 'Name=status,Values=available')
$ebsList = @($unattachedEbs.Volumes)

$eips = Invoke-AwsJson -Arguments @('ec2', 'describe-addresses')
$eipList = @($eips.Addresses)

$nats = Invoke-AwsJson -Arguments @('ec2', 'describe-nat-gateways', '--filter', 'Name=state,Values=available,pending')
$natList = @($nats.NatGateways)

$allBuckets = Invoke-AwsJson -Arguments @('s3api', 'list-buckets')
$tvcBuckets = @($allBuckets.Buckets | Where-Object { $_.Name -like "tvc-$Environment-*" -or $_.Name -eq $stateBucket })

$cfDist = Invoke-AwsJson -Arguments @('cloudfront', 'list-distributions')
$cfItems = @()
if ($cfDist -and $cfDist.DistributionList -and $cfDist.DistributionList.Items) {
  $cfItems = @($cfDist.DistributionList.Items | Where-Object { $_.Comment -like "tvc-$Environment*" })
}

Write-Host "  1. EC2 (tag Project=TransVidCloud, mọi state trừ terminated): $($ec2List.Count)" -ForegroundColor $(if ($ec2List.Count -eq 0) { 'Green' } else { 'Red' })
Write-Host "  2. EBS Volumes trạng thái available (unattached)          : $($ebsList.Count)" -ForegroundColor $(if ($ebsList.Count -eq 0) { 'Green' } else { 'Red' })
Write-Host "  3. Elastic IPs (kiểm tra AssociationId nếu có)            : $($eipList.Count)" -ForegroundColor $(if ($eipList.Count -eq 0) { 'Green' } else { 'Yellow' })
Write-Host "  4. NAT Gateways (available/pending)                       : $($natList.Count)" -ForegroundColor $(if ($natList.Count -eq 0) { 'Green' } else { 'Red' })
Write-Host "  5. S3 Buckets (tvc-$Environment-* / state)                : $($tvcBuckets.Count) $($tvcBuckets.Name -join ', ')" -ForegroundColor $(if ($tvcBuckets.Count -eq 0) { 'Green' } else { 'Yellow' })
Write-Host "  6. CloudFront Distributions (tvc-$Environment*)           : $($cfItems.Count)" -ForegroundColor $(if ($cfItems.Count -eq 0) { 'Green' } else { 'Red' })

Write-Host ""
Write-Host "CÁC VIỆC THỦ CÔNG CẦN LƯU Ý SAU KHI CHẠY SCRIPT:" -ForegroundColor Cyan
Write-Host "  1. Cloudflare (ngoài AWS): Xóa Cloudflare Tunnel và các bản ghi DNS CNAME liên quan (vbeeaistt.com / api.vbeeaistt.com / ACM CNAME)." -ForegroundColor White
Write-Host "  2. IAM & Security        : Nếu kết thúc hẳn dự án, thu hồi Access Keys hoặc xóa IAM users (luu-cloud, nguyen-cloud)." -ForegroundColor White
Write-Host "  3. Billing Audit (24-48h): Giữ nguyên AWS Budgets (`$25/`$50) và mở AWS Cost Explorer / Bills để xác nhận chi phí ngày về `$0.00." -ForegroundColor White

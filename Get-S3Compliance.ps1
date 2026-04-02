param (
    [hashtable]$RoleArns,
    [array]$Regions, 
    [string]$ExternalId,
    [System.Management.Automation.PSCredential]$awsCred,
    $SetAWSSessionFn
)

Import-Module AWS.Tools.S3 -ErrorAction Stop
Import-Module AWS.Tools.CloudWatch -ErrorAction Stop

# Inject pipeline authentication function into runspace
Set-Item function:Set-AWSSession $SetAWSSessionFn

$Today = (Get-Date).ToUniversalTime()
$cwStartTime = $Today.AddDays(-2)

# High-level try/catch for session establishment
try {
    $SessionStatus = Set-AWSSession -RoleArns $RoleArns -ExternalId $ExternalId -awsCred $awsCred
}
catch {
    [PSCustomObject]@{
        ComplianceCheck  = "S3BucketMetricsAndTags"
        ComplianceResult = "FAIL"
        Info             = @("Critical Error: Failed to establish AWS Sessions - $($_.Exception.Message)")
        Date             = $Today
    } | ConvertTo-Json -Depth 4
    exit
}

$Results = @{
    Date    = $Today
    Buckets = @{}
}

$FinalStatus = "PASS"
$InfoArray   = @()

# 1. MULTIPLE ACCOUNTS LOGIC
foreach ($aws_profile in $RoleArns.Keys) {

    if ($SessionStatus[$aws_profile] -eq $false) {
        Write-Host "Session '$aws_profile' is not valid. Skipping..."
        $FinalStatus = "FAIL"
        $InfoArray += "Account [${aws_profile}]: Session is not valid"
        continue
    }

    # 2. EXCEPTIONAL HANDLING: Fetch buckets safely
    try {
        $allBuckets = Get-S3Bucket -ProfileName $aws_profile -ErrorAction Stop
    }
    catch {
        $FinalStatus = "FAIL"
        $InfoArray += "Account [${aws_profile}]: Failed to retrieve S3 buckets - $($_.Exception.Message)"
        continue
    }

    foreach ($bucket in $allBuckets) {
        
        $bucketName = $bucket.BucketName

        # Resolve Region Safely
        try {
            $loc = Get-S3BucketLocation -BucketName $bucketName -ProfileName $aws_profile -ErrorAction Stop
            $region = $loc.Value
            if ([string]::IsNullOrWhiteSpace($region) -or $region -eq "NONE") { $region = "us-east-1" }
            if ($region -eq "EU") { $region = "eu-west-1" } 
        }
        catch {
            $region = "us-east-1" # Fallback if API fails
        }

        $customerName = "N/A"
        $hasCustomerTag = $false
        $sizeBytes = 0

        # EXCEPTIONAL HANDLING: Fetch tags safely
        try {
            $tags = Get-S3BucketTagging -BucketName $bucketName -Region $region -ProfileName $aws_profile -ErrorAction Stop
            
            if ($tags) {
                $tagList = if ($null -ne $tags.TagSet) { $tags.TagSet } else { $tags }
                
                foreach ($t in $tagList) {
                    if ($t.Key -match "(?i)^customer$") {
                        $customerName = $t.Value
                        $hasCustomerTag = $true
                        break
                    }
                }
            }
        } 
        catch { 
            # Bucket has no tags or access is denied. Caught by compliance check below.
        }

        # Compliance Check: If it is missing the customer tag, mark as FAIL
        if (-not $hasCustomerTag) {
            $FinalStatus = "FAIL"
            $InfoArray += "Account [${aws_profile}] | Region [${region}] | Bucket [${bucketName}]: Missing 'customer' tag"
        }

        # EXCEPTIONAL HANDLING: Fetch CloudWatch metrics safely
        $dimBucket = New-Object Amazon.CloudWatch.Model.Dimension -Property @{ Name = "BucketName"; Value = $bucketName }
        $dimStorage = New-Object Amazon.CloudWatch.Model.Dimension -Property @{ Name = "StorageType"; Value = "StandardStorage" }

        try {
            $stats = Get-CWMetricStatistic -Namespace "AWS/S3" -MetricName "BucketSizeBytes" `
                -Dimension @($dimBucket, $dimStorage) -StartTime $cwStartTime -EndTime $Today `
                -Period 86400 -Statistic "Average" -Region $region -ProfileName $aws_profile -ErrorAction Stop
            
            if ($stats.Datapoints -and $stats.Datapoints.Count -gt 0) {
                $latestSize = $stats.Datapoints | Sort-Object Timestamp -Descending | Select-Object -First 1
                $sizeBytes = [int64]$latestSize.Average
            }
        } 
        catch { 
            $FinalStatus = "FAIL"
            $InfoArray += "Account [${aws_profile}] | Region [${region}] | Bucket [${bucketName}]: Failed to retrieve CloudWatch size metrics"
        }

        # Record internal metrics mapping 
        $Results.Buckets[$bucketName] = @{
            AccountID    = $aws_profile
            Region       = $region
            CustomerName = $customerName
            SizeGB       = [math]::Round($sizeBytes / 1GB, 2)
            Status       = if ($hasCustomerTag) { "COMPLIANT" } else { "NON-COMPLIANT" }
        }
    }
}

if ($InfoArray.Count -eq 0) {
    $InfoArray += "All Passed"
}

# 3. DMZ SCHEMA FORMAT
[PSCustomObject]@{
    ComplianceCheck  = "S3BucketMetricsAndTags"
    ComplianceResult = $FinalStatus
    Info             = $InfoArray
    Date             = $Today
} | ConvertTo-Json -Depth 4
<#
===============================================================================
 A-Account Automation for Secret Server Cloud - All Domains
 Purpose:
   Automate onboarding of specific A- accounts from a CSV into user-accessible
   A- folders in Secret Server Cloud.

 Behavior:
   - Reads one or more CSV files from:
       C:\Scripts\API_Automation\Pending
     Each CSV:
       * Has NO header row.
       * Each line is:
           Column 1 = Domain
           Column 2 = A-Account (e.g., A-Matthew.Brink)
           Column 3 = EndUserUPN (e.g., matthew_brink@mcafee.com)

   - For each row:
       1. Use Domain to select:
            - Unmanaged Privileged Accounts folder for that domain
            - A- Accounts parent folder for that domain
       2. Find matching secret in that domain's Unmanaged folder whose name
          ends with "\A-Account" (domain prefix may vary).
       3. Look up SSC UserId by EndUserUPN via /api/v1/users/lookup.
       4. Create or reuse a per-user A- folder under that domain's A-Accounts
          parent folder.
       5. Break inheritance on the folder.
       6. Adjust folder permissions per design.
       7. Move the secret into the folder.

   - After successfully processing a CSV (regardless of per-row success),
     the CSV is moved to:
       C:\Scripts\API_Automation\Pending\Complete

   - Optional Dry Run (-WhatIf) that performs no writes (no POST/PUT/DELETE).

 Paths:
   Script (recommended):
     C:\Scripts\API_Automation\Scripts\Master_Bulk_AAccount.ps1

   CSV Input:
     C:\Scripts\API_Automation\Pending

   Processed CSV:
     C:\Scripts\API_Automation\Pending\Complete

   Logs (global, per-secret, summary CSV):
     C:\Scripts\API_Automation\Logs

 Date:    11/19/2025
 Author:  Matthew Brink
 Email:   matthew_brink@mcafee.com
===============================================================================
#>

param(
    [switch]$WhatIf   # Dry run: no POST/PUT/DELETE calls
)

# =============================================================================
# CONFIGURATION
# =============================================================================

# Base SSC URL (no trailing slash)
$BaseUrl = "https://mcafee.secretservercloud.com"

# Bearer token (must be valid when you run the script)
# NOTE: Replace this with a current token or mechanism of your choice.
$BearerToken = "<Actual Token>"

# Domain -> Folder ID mapping
# Each entry defines the Unmanaged Privileged Accounts folder and
# the A-Accounts parent folder for that domain.
$DomainFolderMap = @{
    "AVERTLABS.INTERNAL"        = @{ Unmanaged = 1513; AAccounts = 1447 }
    "AWS.AVERTLABS.INTERNAL"    = @{ Unmanaged = 1515; AAccounts = 1448 }
    "AWS.INTERNALZONE.COM"      = @{ Unmanaged = 1516; AAccounts = 1411 }
    "AWS.PROD.MCAFEE.COM"       = @{ Unmanaged = 1517; AAccounts = 1144 }
    "BUILD.MCAFEE.IO"           = @{ Unmanaged = 1805; AAccounts = 1690 }
    "CORP.AVERTLABS.INTERNAL"   = @{ Unmanaged = 1514; AAccounts = 1449 }
    "CORPZONE.INTERNALZONE.COM" = @{ Unmanaged = 126;  AAccounts = 130  }
    "INTERNALZONE.COM"          = @{ Unmanaged = 1518; AAccounts = 1402 }
    "LAB.MCAFEE.IO"             = @{ Unmanaged = 1556; AAccounts = 1546 }
    "MCAFEE.INT"                = @{ Unmanaged = 1519; AAccounts = 1381 }
    "PROD.MCAFEE.COM"           = @{ Unmanaged = 1312; AAccounts = 131  }
    "PROD.MCAFEE.IO"            = @{ Unmanaged = 1824; AAccounts = 1894 }
    "AVERT.MCAFEE.IO"           = @{ Unmanaged = 4170; AAccounts = 3996 }
    "MCAFEE.IO"                 = @{ Unmanaged = 4171; AAccounts = 3989 }
}

# These will be set per-row based on DomainFolderMap
$UnmanagedFolderId      = $null
$AAccountParentFolderId = $null

# Discovery wait time (seconds)
$DiscoveryWaitSeconds = 15

# Root paths
$ScriptRoot   = "C:\Scripts\API_Automation"
$PendingPath  = Join-Path $ScriptRoot "Pending"
$CompletePath = Join-Path $PendingPath "Complete"
$LogRoot      = Join-Path $ScriptRoot "Logs"

# Ensure directories exist
foreach ($path in @($PendingPath, $CompletePath, $LogRoot)) {
    if (-not (Test-Path $path)) {
        New-Item -ItemType Directory -Path $path | Out-Null
    }
}

# Load System.Web for UrlEncode
Add-Type -AssemblyName System.Web

# =============================================================================
# LOGGING SETUP
# =============================================================================

$timestamp     = Get-Date -Format "yyyyMMdd_HHmmss"
$GlobalLogPath = Join-Path $LogRoot "AAccountAutomation_Log_$timestamp.txt"
$CsvPath       = Join-Path $LogRoot "AAccountAutomation_Results_$timestamp.csv"

function Write-Log {
    param([string]$Message)

    $ts = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    $line = "$ts  $Message"
    $line | Out-File -FilePath $GlobalLogPath -Append -Encoding utf8
    Write-Host $Message
}

function Write-SecretLog {
    param(
        [int]$SecretId,
        [string]$Message
    )

    $ts = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    $secretLog = Join-Path $LogRoot "Secret_$SecretId.log"
    "$ts  $Message" | Out-File -FilePath $secretLog -Append -Encoding utf8
}

# =============================================================================
# COMMON HELPERS
# =============================================================================

function Get-AuthHeaders {
    @{
        "Authorization" = "Bearer $BearerToken"
        "Accept"        = "application/json"
        "Content-Type"  = "application/json"
    }
}

function Invoke-SSCGet {
    param(
        [Parameter(Mandatory = $true)][string]$Uri
    )
    $headers = Get-AuthHeaders
    Invoke-RestMethod -Uri $Uri -Headers $headers -Method GET -ErrorAction Stop
}

function Invoke-SSCPost {
    param(
        [Parameter(Mandatory = $true)][string]$Uri,
        [Parameter(Mandatory = $true)][hashtable]$Body
    )
    $headers = Get-AuthHeaders
    $json    = $Body | ConvertTo-Json -Depth 10

    if ($WhatIf) {
        Write-Log "WHATIF: Would POST $Uri"
        Write-Log "WHATIF: Body = $json"
        return $null
    }

    Invoke-RestMethod -Uri $Uri -Headers $headers -Method POST -Body $json -ErrorAction Stop
}

function Invoke-SSCPut {
    param(
        [Parameter(Mandatory = $true)][string]$Uri,
        [Parameter(Mandatory = $true)][hashtable]$Body
    )
    $headers = Get-AuthHeaders
    $json    = $Body | ConvertTo-Json -Depth 10

    if ($WhatIf) {
        Write-Log "WHATIF: Would PUT $Uri"
        Write-Log "WHATIF: Body = $json"
        return $null
    }

    Invoke-RestMethod -Uri $Uri -Headers $headers -Method PUT -Body $json -ErrorAction Stop
}

function Invoke-SSCDelete {
    param(
        [Parameter(Mandatory = $true)][string]$Uri
    )
    $headers = Get-AuthHeaders

    if ($WhatIf) {
        Write-Log "WHATIF: Would DELETE $Uri"
        return
    }

    Invoke-RestMethod -Uri $Uri -Headers $headers -Method DELETE -ErrorAction Stop
}

function Get-FolderSafeName {
    param(
        [Parameter(Mandatory = $true)]
        [string]$InputName
    )

    if ($InputName -match "\\") {
        return ($InputName.Split("\")[-1])
    }

    return $InputName
}

function Get-AAccountNameFromSecretName {
    param(
        [Parameter(Mandatory = $true)][string]$SecretName
    )

    if ($SecretName -match "\\") {
        return ($SecretName.Split("\")[-1])   # e.g., "A-First.Last" or "000-TestSecret"
    }
    return $SecretName
}

function Get-SSCFolderByName {
    param(
        [Parameter(Mandatory = $true)][int]$ParentFolderId,
        [Parameter(Mandatory = $true)][string]$FolderName
    )

    # Use correct API parameters:
    #   - filter.parentFolderId
    #   - filter.limitToDirectDescendents=true
    #   - filter.searchText (substring)
    # Then exact-match in PowerShell.
    $encoded = [System.Web.HttpUtility]::UrlEncode($FolderName)

    $uri = "$BaseUrl/api/v1/folders?" +
           "filter.parentFolderId=$ParentFolderId" +
           "&filter.limitToDirectDescendents=true" +
           "&filter.searchText=$encoded" +
           "&skip=0&take=500"

    try {
        $resp = Invoke-SSCGet -Uri $uri

        if ($resp.records -and $resp.records.Count -gt 0) {
            $exact = $resp.records |
                Where-Object { $_.folderName -ieq $FolderName } |
                Select-Object -First 1

            return $exact
        }
    }
    catch {
        Write-Log "  WARNING: Folder lookup failed: $($_.Exception.Message)"
    }

    return $null
}

function Import-AAccountCsvMappings {
    param(
        [Parameter(Mandatory = $true)][string]$CsvFile
    )

    Write-Log "Importing CSV mapping file (no headers): $CsvFile"

    $lines = Get-Content -Path $CsvFile | Where-Object { $_.Trim() -ne "" }

    if (-not $lines -or $lines.Count -eq 0) {
        throw "CSV '$CsvFile' appears empty."
    }

    $rows = @()
    foreach ($line in $lines) {
        # Expect: Domain,AAccount,UPN
        $parts = $line.Split(',', 3)
        if ($parts.Count -lt 3) {
            Write-Log "  WARNING: Line in '$CsvFile' does not contain three columns. Line: '$line'"
            continue
        }

        $domain     = $parts[0].Trim()
        $aAccount   = $parts[1].Trim()
        $endUserUpn = $parts[2].Trim()

        if ([string]::IsNullOrWhiteSpace($domain) -or
            [string]::IsNullOrWhiteSpace($aAccount) -or
            [string]::IsNullOrWhiteSpace($endUserUpn)) {
            Write-Log "  WARNING: Line in '$CsvFile' has blank Domain, AAccount, or UPN. Line: '$line'"
            continue
        }

        $rows += [PSCustomObject]@{
            Domain     = $domain
            AAccount   = $aAccount
            EndUserUPN = $endUserUpn
        }
    }

    if ($rows.Count -eq 0) {
        throw "CSV '$CsvFile' has no valid lines after parsing."
    }

    return [PSCustomObject]@{
        Rows = $rows
    }
}

function Get-UserIdFromUPN {
    param([string]$UPN)

    $encoded = [System.Web.HttpUtility]::UrlEncode($UPN)
    $uri = "$BaseUrl/api/v1/users/lookup?filter.searchText=$encoded&filter.includeInactive=false&skip=0&take=50"

    $resp = Invoke-SSCGet -Uri $uri

    if (-not $resp.records -or $resp.records.Count -lt 1) {
        throw "UPN '$UPN' not found in SSC user lookup."
    }

    return [int]$resp.records[0].id
}

# =============================================================================
# DISCOVERY
# =============================================================================

function Start-SSCDiscoveryScan {
    Write-Log "Starting Discovery and ComputerScan via /api/v1/discovery/run/ ..."

    if ($WhatIf) {
        Write-Log "WHATIF: Would POST discovery and computer scan commands. Skipping in dry run."
        return
    }

    $uri     = "$BaseUrl/api/v1/discovery/run/"
    $headers = Get-AuthHeaders

    $discoveryBody = @{
        data = @{
            commandType = "Discovery"
        }
    } | ConvertTo-Json

    Invoke-RestMethod -Uri $uri -Headers $headers -Method POST -Body $discoveryBody -ErrorAction Stop
    Write-Log "Discovery command submitted."

    Write-Log "Waiting $DiscoveryWaitSeconds seconds before ComputerScan..."
    Start-Sleep -Seconds $DiscoveryWaitSeconds

    $computerScanBody = @{
        data = @{
            commandType = "ComputerScan"
        }
    } | ConvertTo-Json

    Invoke-RestMethod -Uri $uri -Headers $headers -Method POST -Body $computerScanBody -ErrorAction Stop
    Write-Log "ComputerScan command submitted."
}

# =============================================================================
# SECRET LOOKUP FOR A GIVEN UNMANAGED FOLDER
# =============================================================================

function Get-AllAAccountSecrets {
    param(
        [Parameter(Mandatory = $true)][int]$FolderId
    )

    $uri = "$BaseUrl/api/v1/secrets?filter.folderId=$FolderId&filter.includeRestricted=true&filter.includeSubFolders=true&skip=0&take=500"
    Write-Log "Retrieving secrets from folder $FolderId using v1 (includeRestricted=true, includeSubFolders=true)..."

    $resp = Invoke-SSCGet -Uri $uri

    if (-not $resp.records) {
        Write-Log "No secrets returned from folder $FolderId."
        return @()
    }

    # No A- filter; we support arbitrary names (e.g., 000-TestSecret or A-User)
    $records = $resp.records

    Write-Log "Found $($records.Count) secrets in folder $FolderId."

    return $records
}

# =============================================================================
# FOLDER OPERATIONS
# =============================================================================

function New-SSCAAccountFolder {
    param(
        [Parameter(Mandatory = $true)][string]$FolderName,
        [Parameter(Mandatory = $true)][int]$SecretId
    )

    $uri  = "$BaseUrl/api/v1/folders"
    $body = @{
        folderName          = $FolderName
        folderTypeId        = 1
        parentFolderId      = $AAccountParentFolderId
        inheritPermissions  = $true
        inheritSecretPolicy = $true
    }

    Write-Log        "  Creating new folder '$FolderName' under parent $AAccountParentFolderId..."
    Write-SecretLog  -SecretId $SecretId -Message "Creating folder '$FolderName' under parent $AAccountParentFolderId."

    if ($WhatIf) {
        Write-Log       "WHATIF: Would create folder '$FolderName'."
        Write-SecretLog -SecretId $SecretId -Message "WHATIF: Would create folder '$FolderName'."
        return 999999
    }

    $resp = Invoke-SSCPost -Uri $uri -Body $body

    if (-not $resp -or -not $resp.id) {
        throw "Folder creation did not return an Id. Raw response: $($resp | ConvertTo-Json -Depth 10)"
    }

    Write-Log       "  Folder created. Id: $($resp.id)"
    Write-SecretLog -SecretId $SecretId -Message "Folder created. Id: $($resp.id)."
    return [int]$resp.id
}

function Disable-SSCFolderInheritance {
    param(
        [Parameter(Mandatory = $true)][int]$FolderId,
        [Parameter(Mandatory = $true)][int]$SecretId
    )

    Write-Log       "  Breaking inheritance on FolderId $FolderId..."
    Write-SecretLog -SecretId $SecretId -Message "Breaking inheritance on FolderId $FolderId..."

    $getUri    = "$BaseUrl/api/v1/folders/$FolderId"
    $headers   = Get-AuthHeaders
    $folderObj = Invoke-RestMethod -Uri $getUri -Headers $headers -Method GET -ErrorAction Stop

    if (-not $folderObj.id) {
        throw "Failed to retrieve folder $FolderId details."
    }

    $updateBody = @{
        folderName          = $folderObj.folderName
        folderTypeId        = $folderObj.folderTypeId
        id                  = $folderObj.id
        inheritPermissions  = $false
        inheritSecretPolicy = $false
        parentFolderId      = $folderObj.parentFolderId
        secretPolicyId      = $folderObj.secretPolicyId
    }

    $putUri = "$BaseUrl/api/v1/folders/$FolderId"

    if ($WhatIf) {
        Write-Log       "WHATIF: Would PUT $putUri to disable inheritance."
        Write-SecretLog -SecretId $SecretId -Message "WHATIF: Would disable inheritance on folder $FolderId."
        return
    }

    Invoke-SSCPut -Uri $putUri -Body $updateBody

    Write-Log       "  Inheritance disabled on folder $FolderId."
    Write-SecretLog -SecretId $SecretId -Message "Inheritance disabled on folder $FolderId."
}

# =============================================================================
# FOLDER PERMISSIONS (ADJUST PER DESIGN)
# =============================================================================

function Set-SSCAAccountFolderPermissions {
    param(
        [Parameter(Mandatory = $true)][int]$FolderId,
        [Parameter(Mandatory = $true)][int]$EndUserId,
        [Parameter(Mandatory = $true)][int]$SecretId
    )

    Write-Log       "  Fetching current folder permissions for FolderId $FolderId..."
    Write-SecretLog -SecretId $SecretId -Message "Fetching current folder permissions for FolderId $FolderId..."

    $headers = Get-AuthHeaders
    $getUri  = "$BaseUrl/api/v1/folder-permissions?filter.folderId=$FolderId&skip=0&take=100"
    $permList = (Invoke-RestMethod -Uri $getUri -Headers $headers -Method GET -ErrorAction Stop).records

    if (-not $permList) {
        Write-Log       "  No existing folder permissions found for FolderId $FolderId."
        Write-SecretLog -SecretId $SecretId -Message "No existing folder permissions found for FolderId $FolderId."
    }

    # 1. Delete groupName "AD.SSC.Perm.ElevatedAccts"
    $elevatedPerms = $permList | Where-Object { $_.groupName -eq "AD.SSC.Perm.ElevatedAccts" }
    foreach ($perm in $elevatedPerms) {
        $delUri = "$BaseUrl/api/v1/folder-permissions/$($perm.id)"
        Write-Log       "  Deleting folder-permission Id $($perm.id) for group AD.SSC.Perm.ElevatedAccts..."
        Write-SecretLog -SecretId $SecretId -Message "Deleting folder-permission Id $($perm.id) for group AD.SSC.Perm.ElevatedAccts..."

        Invoke-SSCDelete -Uri $delUri
    }

    # 2. Update groupName "AD.SSC.Role.Admin" to secretAccessRoleName = List
    $adminPerms = $permList | Where-Object { $_.groupName -eq "AD.SSC.Role.Admin" }
    foreach ($perm in $adminPerms) {
        $updateUri  = "$BaseUrl/api/v1/folder-permissions/$($perm.id)"
        $updateBody = @{
            id                   = $perm.id
            folderId             = $FolderId
            groupId              = $perm.groupId
            folderAccessRoleName = $perm.folderAccessRoleName
            secretAccessRoleName = "List"
        }
        Write-Log       "  Updating AD.SSC.Role.Admin permission Id $($perm.id) to secretAccessRoleName=List..."
        Write-SecretLog -SecretId $SecretId -Message "Updating AD.SSC.Role.Admin permission Id $($perm.id) to secretAccessRoleName=List..."

        Invoke-SSCPut -Uri $updateUri -Body $updateBody
    }

    # 3. Update userName "SSC_TSS" to secretAccessRoleName = View
    $tssPerms = $permList | Where-Object { $_.userName -eq "SSC_TSS" }
    foreach ($perm in $tssPerms) {
        $updateUri  = "$BaseUrl/api/v1/folder-permissions/$($perm.id)"
        $updateBody = @{
            id                   = $perm.id
            folderId             = $FolderId
            userId               = $perm.userId
            folderAccessRoleName = $perm.folderAccessRoleName
            secretAccessRoleName = "View"
        }
        Write-Log       "  Updating SSC_TSS permission Id $($perm.id) to secretAccessRoleName=View..."
        Write-SecretLog -SecretId $SecretId -Message "Updating SSC_TSS permission Id $($perm.id) to secretAccessRoleName=View..."

        Invoke-SSCPut -Uri $updateUri -Body $updateBody
    }

    # 4. Add new permission for the end user: Add Secret / Edit
    Write-Log       "  Adding end user Id $EndUserId to FolderId $FolderId with Add Secret/Edit..."
    Write-SecretLog -SecretId $SecretId -Message "Adding end user Id $EndUserId to FolderId $FolderId with Add Secret/Edit..."

    $addUri  = "$BaseUrl/api/v1/folder-permissions"
    $addBody = @{
        folderId             = $FolderId
        userId               = $EndUserId
        folderAccessRoleName = "Add Secret"
        secretAccessRoleName = "Edit"
    }
    Invoke-SSCPost -Uri $addUri -Body $addBody

    Write-Log       "  Folder permissions updated for FolderId $FolderId."
    Write-SecretLog -SecretId $SecretId -Message "Folder permissions updated for FolderId $FolderId."
}

# =============================================================================
# SECRET MOVE
# =============================================================================

function Move-SSCSecretToFolder {
    param(
        [Parameter(Mandatory = $true)][int]$SecretId,
        [Parameter(Mandatory = $true)][int]$TargetFolderId
    )

    Write-Log       "  Moving secret Id $SecretId to FolderId $TargetFolderId via bulk-secret-operations..."
    Write-SecretLog -SecretId $SecretId -Message "Moving secret Id $SecretId to FolderId $TargetFolderId via bulk-secret-operations..."

    $uri  = "$BaseUrl/api/v1/bulk-secret-operations/move-to-folder"
    $body = @{
        data = @{
            secretIds = @($SecretId)
            folderId  = $TargetFolderId
        }
    }

    Invoke-SSCPost -Uri $uri -Body $body

    Write-Log       "  Move request submitted for secret Id $SecretId."
    Write-SecretLog -SecretId $SecretId -Message "Move request submitted for secret Id $SecretId."
}

# =============================================================================
# MAIN EXECUTION FLOW (CSV-DRIVEN BULK MODE)
# =============================================================================

Write-Host "====================================================="
Write-Host " A-Account Automation for Secret Server Cloud - Bulk"
Write-Host " (CSV-driven, domain aware, no headers)"
Write-Host " WhatIf: $WhatIf"
Write-Host "====================================================="

Write-Log "Script started. WhatIf = $WhatIf"

$Summary       = @()
$SuccessCount  = 0
$ErrorCount    = 0
$SkippedCount  = 0

# Cache per-domain secrets so we only query each unmanaged folder once
$DomainSecretCache = @{}   # Domain -> @{ UnmanagedId; AParentId; SecretMap }

try {
    # Step 1: Kick off discovery and wait (once for the entire run)
    Write-Log  "Step 1: Discovery"
    Start-SSCDiscoveryScan

    # Step 2: Process each pending CSV file
    Write-Log  "Step 2: Processing CSV files from $PendingPath"
    $csvFiles = Get-ChildItem -Path $PendingPath -Filter *.csv -ErrorAction SilentlyContinue

    if (-not $csvFiles -or $csvFiles.Count -eq 0) {
        Write-Log "No CSV files found in $PendingPath. Exiting."
        Write-Host "No CSV found. Nothing to do."
        return
    }

    foreach ($csv in $csvFiles) {

        Write-Log "Processing CSV file: $($csv.FullName)"

        try {
            $mapping = Import-AAccountCsvMappings -CsvFile $csv.FullName
        }
        catch {
            $msg = "ERROR: Failed to import CSV '$($csv.FullName)': $($_.Exception.Message)"
            Write-Log $msg
            continue
        }

        $rows = $mapping.Rows

        foreach ($row in $rows) {

            $Domain       = $row.Domain
            $AAccountName = $row.AAccount
            $UPN          = $row.EndUserUPN

            Write-Host ""
            Write-Host "-----------------------------------------------------" -ForegroundColor White
            Write-Host "Processing A-Account from CSV: $AAccountName" -ForegroundColor White
            Write-Host "  Domain : $Domain" -ForegroundColor White
            Write-Host "  UPN    : $UPN" -ForegroundColor White

            if (-not $DomainFolderMap.ContainsKey($Domain)) {
                $msg = "Domain '$Domain' is not defined in DomainFolderMap. Skipping."
                Write-Log $msg

                $Result = [PSCustomObject]@{
                    SecretId          = $null
                    SecretName        = $null
                    AAccountName      = $AAccountName
                    ResolvedUserUPN   = $UPN
                    ResolvedUserId    = $null
                    ResolutionSource  = "CSV"
                    FolderName        = $AAccountName
                    NewFolderId       = $null
                    Status            = "Skipped"
                    ErrorMessage      = "Unknown domain"
                }
                $Summary += $Result
                $SkippedCount++
                continue
            }

            # Build or retrieve per-domain secret cache
            if (-not $DomainSecretCache.ContainsKey($Domain)) {
                $domainFolders = $DomainFolderMap[$Domain]
                $domainUnmanagedId = [int]$domainFolders.Unmanaged
                $domainAParentId   = [int]$domainFolders.AAccounts

                Write-Log "Building secret cache for domain '$Domain' from Unmanaged folder $domainUnmanagedId..."

                $domainSecrets = Get-AllAAccountSecrets -FolderId $domainUnmanagedId

                $domainSecretMap = @{}
                foreach ($secret in $domainSecrets) {
                    $secretName   = $secret.name
                    $nameKey      = Get-AAccountNameFromSecretName -SecretName $secretName
                    if (-not [string]::IsNullOrWhiteSpace($nameKey)) {
                        $domainSecretMap[$nameKey] = $secret
                    }
                }

                $DomainSecretCache[$Domain] = @{
                    UnmanagedId = $domainUnmanagedId
                    AParentId   = $domainAParentId
                    SecretMap   = $domainSecretMap
                }
            }

            $domainInfo        = $DomainSecretCache[$Domain]
            $UnmanagedFolderId = [int]$domainInfo.UnmanagedId
            $AAccountParentFolderId = [int]$domainInfo.AParentId
            $SecretMap         = $domainInfo.SecretMap

            # Find corresponding secret for this A-Account in this domain
            if (-not $SecretMap.ContainsKey($AAccountName)) {
                $msg = "No secret found in folder $UnmanagedFolderId for A-Account '$AAccountName'. Skipping."
                Write-Log $msg

                $Result = [PSCustomObject]@{
                    SecretId          = $null
                    SecretName        = $null
                    AAccountName      = $AAccountName
                    ResolvedUserUPN   = $UPN
                    ResolvedUserId    = $null
                    ResolutionSource  = "CSV"
                    FolderName        = $AAccountName
                    NewFolderId       = $null
                    Status            = "Skipped"
                    ErrorMessage      = "No matching secret in unmanaged folder"
                }
                $Summary += $Result
                $SkippedCount++
                continue
            }

            $secret     = $SecretMap[$AAccountName]
            $SecretId   = [int]$secret.id
            $SecretName = $secret.name

            Write-Log       "Processing secret for A-Account '$AAccountName' in domain '$Domain': Id=$SecretId, Name='$SecretName'"
            Write-SecretLog -SecretId $SecretId -Message "Starting processing for secret '$SecretName' (A-Account '$AAccountName', Domain '$Domain')."

            $Result = [PSCustomObject]@{
                SecretId          = $SecretId
                SecretName        = $SecretName
                AAccountName      = $AAccountName
                ResolvedUserUPN   = $UPN
                ResolvedUserId    = $null
                ResolutionSource  = "CSV"
                FolderName        = $AAccountName
                NewFolderId       = $null
                Status            = "Unknown"
                ErrorMessage      = $null
            }

            try {
                # Resolve user from UPN via SSC
                Write-Log       "  Resolving UserId from UPN '$UPN'..."
                Write-SecretLog -SecretId $SecretId -Message "Resolving UserId from UPN '$UPN'..."

                $EndUserId = Get-UserIdFromUPN -UPN $UPN
                $Result.ResolvedUserId = $EndUserId

                Write-Log       "  Resolved UserId: $EndUserId"
                Write-SecretLog -SecretId $SecretId -Message "Resolved UserId: $EndUserId"

                # Prepare folder name
                $FolderName = Get-FolderSafeName -InputName $AAccountName
                $Result.FolderName = $FolderName

                # Check if folder already exists before creating
                Write-Log "  Checking if folder '$FolderName' already exists under parent $AAccountParentFolderId..."
                $existingFolder = Get-SSCFolderByName -ParentFolderId $AAccountParentFolderId -FolderName $FolderName

                if ($existingFolder) {
                    $NewFolderId = [int]$existingFolder.id
                    Write-Log       "  Folder already exists. Using existing FolderId: $NewFolderId"
                    Write-SecretLog -SecretId $SecretId -Message "Folder already exists. Using existing FolderId: $NewFolderId"
                }
                else {
                    Write-Log       "  Folder does not exist. Creating new folder '$FolderName'..."
                    Write-SecretLog -SecretId $SecretId -Message "Creating new folder '$FolderName'..."
                    $NewFolderId = New-SSCAAccountFolder -FolderName $FolderName -SecretId $SecretId
                }

                $Result.NewFolderId = $NewFolderId

                # Break inheritance on folder
                Write-Log       "  Breaking inheritance on folder $NewFolderId..."
                Write-SecretLog -SecretId $SecretId -Message "Breaking inheritance on folder $NewFolderId..."
                Disable-SSCFolderInheritance -FolderId $NewFolderId -SecretId $SecretId

                # Adjust folder permissions per design
                Write-Log       "  Updating folder permissions on folder $NewFolderId..."
                Write-SecretLog -SecretId $SecretId -Message "Updating folder permissions on folder $NewFolderId..."
                Set-SSCAAccountFolderPermissions -FolderId $NewFolderId -EndUserId $EndUserId -SecretId $SecretId

                # Move the secret into the folder
                Write-Log       "  Moving secret Id $SecretId into folder $NewFolderId..."
                Write-SecretLog -SecretId $SecretId -Message "Moving secret Id $SecretId into folder $NewFolderId..."
                Move-SSCSecretToFolder -SecretId $SecretId -TargetFolderId $NewFolderId

                Write-Log       "  Completed processing for secret '$SecretName' (Id: $SecretId)."
                Write-SecretLog -SecretId $SecretId -Message "Completed processing successfully."

                $Result.Status = "Success"
                $SuccessCount++
                $Summary += $Result
            }
            catch {
                $errorMsg = $_.Exception.Message
                Write-Log       "  Error processing A-Account '$AAccountName' / secret '$SecretName' (Id: $SecretId, Domain '$Domain'): $errorMsg"
                Write-SecretLog -SecretId $SecretId -Message "ERROR: $errorMsg"

                $Result.Status       = "Error"
                $Result.ErrorMessage = $errorMsg
                $ErrorCount++
                $Summary += $Result
            }
        }

        # Move processed CSV to Complete
        try {
            $dest = Join-Path $CompletePath $csv.Name
            Move-Item -Path $csv.FullName -Destination $dest -Force
            Write-Log "Moved processed CSV to: $dest"
        }
        catch {
            Write-Log "WARNING: Failed to move CSV '$($csv.FullName)' to '$CompletePath': $($_.Exception.Message)"
        }
    }

    # Export summary CSV
    Write-Log "Exporting summary CSV to $CsvPath"
    $Summary | Export-Csv -Path $CsvPath -NoTypeInformation -Encoding UTF8

    # Summary report
    $TotalProcessed = $SuccessCount + $ErrorCount + $SkippedCount
    Write-Host ""
    Write-Host "====================================================="
    Write-Host " SUMMARY"
    Write-Host "====================================================="
    Write-Host "Total rows processed        : $TotalProcessed"
    Write-Host "Successful                  : $SuccessCount"
    Write-Host "Errors                      : $ErrorCount"
    Write-Host "Skipped                     : $SkippedCount"
    Write-Host "Global log                  : $GlobalLogPath"
    Write-Host "CSV results                 : $CsvPath"
    Write-Host "Per-secret logs folder      : $LogRoot"
    Write-Host "====================================================="

    Write-Log "Summary: Total=$TotalProcessed Success=$SuccessCount Error=$ErrorCount Skipped=$SkippedCount"
    Write-Log "Script completed."
}
catch {
    $fatal = $_.Exception.Message
    Write-Log "FATAL: $fatal"
    Write-Host "A-Account automation failed with a fatal error: $fatal"
    throw
}

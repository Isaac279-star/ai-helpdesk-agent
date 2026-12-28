<#
  ADAgent.ps1 - GLPI-approved Active Directory account unlock agent
  Author: Isaac Sarpong

  Runs ON the domain controller (DC01). Every minute it:
    1. Logs in to GLPI's API as the "adagent" technician user
    2. Looks at open tickets for a follow-up that starts with  /approve-unlock
    3. Checks the approval is valid:
         - the approver is an allowed technician (not the requester)
         - the requester has an AD account inside the allowed OU
         - the account is NOT an admin / protected account
         - the account is actually locked
    4. Unlocks the account using the limited svc-adagent account
    5. Posts the result as a private note on the ticket and writes a log line

  One-time setup (PowerShell as Administrator on DC01):
    Get-Credential "ISARPONG\svc-adagent" | Export-Clixml C:\ADAgent\svc-cred.xml
    (C:\ADAgent\tokens.txt must contain APP=... and USER=... lines)

  Run:
    C:\ADAgent\ADAgent.ps1 -Once    # check once and exit (for testing)
    C:\ADAgent\ADAgent.ps1          # keep checking every 60 seconds
#>
param([switch]$Once)

# ---------------- Settings ----------------
$GlpiUrl         = "http://192.168.74.163/apirest.php"   # Ubuntu VM's IP
$TokensFile      = "C:\ADAgent\tokens.txt"
$CredFile        = "C:\ADAgent\svc-cred.xml"
$LogFile         = "C:\ADAgent\agent.log"
$CheckEvery      = 60
$ApproveCommand  = "/approve-unlock"
$Approvers       = @("tech", "glpi")                     # GLPI logins allowed to approve
$AllowedOU       = "OU=Lab Users,DC=isarpong,DC=lab"     # only unlock users in here
$ProtectedGroups = @("Domain Admins", "Enterprise Admins", "Schema Admins",
                     "Administrators", "Account Operators", "Server Operators",
                     "Backup Operators", "Print Operators")
$NoteMarker      = "[AD AGENT]"

Import-Module ActiveDirectory -ErrorAction Stop

# ---------------- Helpers ----------------
function Write-Log($msg) {
    $line = "{0}  {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $msg
    Write-Host $line
    Add-Content -Path $LogFile -Value $line
}

$tokens   = Get-Content $TokensFile | ConvertFrom-StringData
$AppToken = $tokens.APP
$UserTok  = $tokens.USER
if (-not (Test-Path $CredFile)) {
    throw "Missing $CredFile. Run: Get-Credential 'ISARPONG\svc-adagent' | Export-Clixml $CredFile"
}
$SvcCred = Import-Clixml $CredFile
$script:Session = $null
$UserNames = @{}   # cache: GLPI user id -> login name

function Connect-Glpi {
    $r = Invoke-RestMethod -Uri "$GlpiUrl/initSession" -TimeoutSec 30 -Headers @{
        "App-Token" = $AppToken; "Authorization" = "user_token $UserTok" }
    $script:Session = $r.session_token
}

function Invoke-Glpi($Method, $Path, $Body = $null) {
    $params = @{
        Method      = $Method
        Uri         = "$GlpiUrl/$Path"
        Headers     = @{ "App-Token" = $AppToken; "Session-Token" = $script:Session }
        ContentType = "application/json; charset=utf-8"
        TimeoutSec  = 30
    }
    if ($Body) {
        $json = $Body | ConvertTo-Json -Depth 6
        $params.Body = [System.Text.Encoding]::UTF8.GetBytes($json)
    }
    $r = Invoke-RestMethod @params
    foreach ($item in $r) { $item }   # PowerShell 5.1 returns JSON lists as one object: unroll them
}

function Get-PlainText($html) {
    # GLPI stores follow-ups as (sometimes double-encoded) HTML
    $t = [System.Net.WebUtility]::HtmlDecode([System.Net.WebUtility]::HtmlDecode([string]$html))
    $t = $t -replace "<br\s*/?>", "`n" -replace "<[^>]+>", " "
    return $t.Trim()
}

function Get-GlpiLogin($userId) {
    if (-not $userId -or $userId -eq 0) { return $null }
    if (-not $UserNames.ContainsKey($userId)) {
        $UserNames[$userId] = (Invoke-Glpi GET "User/$userId").name
    }
    return $UserNames[$userId]
}

function Get-Requester($ticketId) {
    try {
        $links = @(Invoke-Glpi GET "Ticket/$ticketId/Ticket_User")
        $req = $links | Where-Object { $_.type -eq 1 } | Select-Object -First 1   # 1 = requester
        if ($req) { return Get-GlpiLogin $req.users_id }
    } catch { }
    $t = Invoke-Glpi GET "Ticket/$ticketId"
    return Get-GlpiLogin $t.users_id_recipient
}

function Add-Note($ticketId, $text) {
    Invoke-Glpi POST "ITILFollowup" @{ input = @{
        itemtype = "Ticket"; items_id = $ticketId; content = $text; is_private = 1 } } | Out-Null
}

function Escape-Ldap($s) {
    return ($s -replace '\\', '\5c' -replace '\*', '\2a' -replace '\(', '\28' -replace '\)', '\29')
}

# ---------------- The safety checks + unlock ----------------
function Invoke-Unlock($sam) {
    # Returns @{ ok = $true/$false; msg = "..." }
    if ($sam -notmatch '^[A-Za-z0-9._-]{1,20}$') {
        return @{ ok = $false; msg = "REFUSED: '$sam' is not a valid username." }
    }
    $u = Get-ADUser -Filter "SamAccountName -eq '$sam'" -Properties LockedOut, adminCount, Enabled
    if (-not $u) {
        return @{ ok = $false; msg = "REFUSED: no AD account named '$sam'." }
    }
    if ($u.DistinguishedName -notlike "*,$AllowedOU") {
        return @{ ok = $false; msg = "REFUSED: '$sam' is outside the allowed OU ($AllowedOU)." }
    }
    $groups = Get-ADGroup -LDAPFilter "(member:1.2.840.113556.1.4.1941:=$(Escape-Ldap $u.DistinguishedName))" |
              Select-Object -ExpandProperty Name
    $hit = $groups | Where-Object { $ProtectedGroups -contains $_ }
    if ($hit -or $u.adminCount -eq 1) {
        $why = if ($hit) { ($hit -join ", ") } else { "adminCount=1" }
        return @{ ok = $false; msg = "REFUSED: '$sam' is a protected/admin account ($why). Escalate to a senior admin." }
    }
    if (-not $u.Enabled) {
        return @{ ok = $false; msg = "REFUSED: '$sam' is disabled (not just locked). Needs manual review." }
    }
    if (-not $u.LockedOut) {
        return @{ ok = $false; msg = "NO ACTION: '$sam' is not locked out." }
    }

    Unlock-ADAccount -Identity $u.DistinguishedName -Credential $SvcCred -ErrorAction Stop
    $after = Get-ADUser -Identity $u.DistinguishedName -Properties LockedOut
    if ($after.LockedOut) {
        return @{ ok = $false; msg = "FAILED: unlock command ran but '$sam' still shows as locked." }
    }
    return @{ ok = $true; msg = "SUCCESS: '$sam' has been unlocked." }
}

# ---------------- One pass over the tickets ----------------
function Invoke-Check {
    if (-not $script:Session) { Connect-Glpi }
    $tickets = @(Invoke-Glpi GET "Ticket?range=0-200") | Where-Object { $_.status -lt 5 }  # 5 solved, 6 closed

    foreach ($t in $tickets) {
        $fups = @()
        try { $fups = @(Invoke-Glpi GET "Ticket/$($t.id)/ITILFollowup") } catch { continue }
        if ($fups.Count -eq 0) { continue }

        # Approvals the agent already answered (each agent note records "approval #<id>")
        $handled = @()
        foreach ($f in $fups) {
            $txt = Get-PlainText $f.content
            if ($txt.StartsWith($NoteMarker)) {
                $handled += [regex]::Matches($txt, 'approval #(\d+)') | ForEach-Object { [int]$_.Groups[1].Value }
            }
        }

        $approval = $fups |
            Where-Object { (Get-PlainText $_.content).StartsWith($ApproveCommand) -and ($handled -notcontains [int]$_.id) } |
            Sort-Object { [int]$_.id } | Select-Object -Last 1
        if (-not $approval) { continue }

        $approver  = Get-GlpiLogin $approval.users_id
        $requester = Get-Requester $t.id
        Write-Log "Ticket #$($t.id): approval #$($approval.id) by '$approver' for requester '$requester'"

        if ($Approvers -notcontains $approver) {
            $result = @{ ok = $false; msg = "REFUSED: '$approver' is not an authorized approver." }
        } elseif ($approver -eq $requester) {
            $result = @{ ok = $false; msg = "REFUSED: requesters cannot approve their own unlock." }
        } elseif (-not $requester) {
            $result = @{ ok = $false; msg = "REFUSED: could not find the ticket's requester." }
        } else {
            try   { $result = Invoke-Unlock $requester }
            catch { $result = @{ ok = $false; msg = "ERROR: $($_.Exception.Message)" } }
        }

        $note = @(
            "$NoteMarker $($result.msg)",
            "Requester: $requester | Approved by: $approver (approval #$($approval.id))",
            "Time: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') | Performed by: svc-adagent on $env:COMPUTERNAME"
        ) -join "`n"
        Add-Note $t.id $note
        Write-Log "Ticket #$($t.id): $($result.msg)"
    }
}

# ---------------- Main ----------------
Write-Log "AD agent started (GLPI: $GlpiUrl, approvers: $($Approvers -join ', '))"
do {
    try { Invoke-Check }
    catch {
        Write-Log "ERROR: $($_.Exception.Message)"
        $script:Session = $null   # log in again next time
    }
    if (-not $Once) { Start-Sleep -Seconds $CheckEvery }
} while (-not $Once)

#Requires -Version 7.0
<#
.SYNOPSIS
  Read-only Azure CLI / Microsoft Graph helpers for the rbac-auditor skill.

.DESCRIPTION
  Dot-source this file. Every Azure call in the audit goes through Invoke-AzJson,
  which refuses anything outside the read-only allowlist (same rules as
  .claude/hooks/readonly_guard.py). Graph calls go through Invoke-GraphGet, which
  only issues GET, follows paging, and strips credential values
  (hint, secretText, key, customKeyIdentifier) from every response.

  On Windows the CLI's bundled python.exe is invoked directly, because az.cmd
  re-parses arguments through cmd.exe and breaks on '&', '|' and parentheses.
#>

$script:AzExe = $null
$script:AzPrefix = @()

function Initialize-AzCli {
    if ($script:AzExe) { return }
    $cmd = Get-Command az -ErrorAction SilentlyContinue
    if (-not $cmd) { throw 'Azure CLI (az) not found on PATH.' }
    if ($IsWindows -and $cmd.Source -match '\.cmd$') {
        $py = Join-Path (Split-Path (Split-Path $cmd.Source)) 'python.exe'
        if (Test-Path $py) {
            $script:AzExe = $py
            $script:AzPrefix = @('-X', 'utf8', '-IBm', 'azure.cli')
            return
        }
    }
    $script:AzExe = $cmd.Source
    $script:AzPrefix = @()
}

# ------------------------------------------------------------------ allowlist
$script:AzAllowed = @(
    'graph query', 'role assignment list', 'role definition list',
    'account show', 'account list', 'account tenant list',
    'account management-group list', 'account management-group show', 'version'
)

function Assert-AzReadOnly {
    param([Parameter(Mandatory)][string[]]$AzArgs)
    $positional = @()
    foreach ($a in $AzArgs) { if ($a.StartsWith('-')) { break }; $positional += $a.ToLowerInvariant() }
    $verb = $positional -join ' '

    if ($verb -eq 'rest') {
        $i = [Array]::IndexOf($AzArgs, '--method')
        if ($i -lt 0 -or $AzArgs[$i + 1] -cne 'GET') { throw "Blocked: az rest requires explicit --method GET." }
        if ($AzArgs -contains '--body' -or $AzArgs -contains '-b') { throw "Blocked: az rest --body is not allowed." }
        $u = [Array]::IndexOf($AzArgs, '--url')
        if ($u -lt 0 -or $AzArgs[$u + 1] -notmatch '^https://graph\.microsoft\.com/') { throw "Blocked: az rest only against Microsoft Graph." }
        return
    }
    if ($positional.Count -gt 0 -and $positional[0] -eq 'ad' -and $positional[-1] -in @('list', 'show')) { return }
    if ($verb -in $script:AzAllowed) { return }
    throw "Blocked: 'az $verb' is not on the read-only allowlist."
}

function New-AzCallError {
    param([string]$StdErr, [string]$Verb)
    $status = ''; $code = ''; $message = $StdErr.Trim()
    if ($StdErr -match 'ERROR:\s*([A-Za-z ]+?)\((\{.*\})\)') {
        $status = $Matches[1].Trim()
        try {
            $j = $Matches[2] | ConvertFrom-Json
            $code = $j.error.code; $message = $j.error.message
        } catch { }
    } elseif ($StdErr -match '\(([A-Za-z]+)\)\s*(.+)') {
        $code = $Matches[1]; $message = $Matches[2]
    }
    if (-not $status -and $StdErr -match '(?i)authorizationfailed|does not have authorization|forbidden') { $status = 'Forbidden' }
    $ex = [System.Exception]::new("az $Verb failed: [$status/$code] $message")
    $ex.Data['Status'] = $status
    $ex.Data['Code'] = $code
    $ex.Data['Detail'] = $message
    return $ex
}

# ------------------------------------------------------------------ fixture mode (tests)
# Use-AzFixture replaces the az process call with canned responses from <dir>/responses.json:
# an array of { match: regex on the joined az arguments, bodyJson: az's stdout, error: az's stderr }.
# The first match wins. The allowlist above still runs on every call. Calls nothing matched are
# recorded in $script:FixtureUnmatched and fail like an az error, so tests can assert on both.
$script:Fixture = $null
$script:FixtureUnmatched = [System.Collections.Generic.List[string]]::new()

function Use-AzFixture {
    param([Parameter(Mandatory)][string]$Dir)
    $path = Join-Path $Dir 'responses.json'
    if (-not (Test-Path -LiteralPath $path)) { throw "Fixture folder '$Dir' has no responses.json." }
    $script:Fixture = @(Get-Content -LiteralPath $path -Raw | ConvertFrom-Json)
}

function Get-FixtureResponse {
    param([string[]]$AzArgs)
    $line = $AzArgs -join ' '
    foreach ($r in $script:Fixture) { if ($line -match $r.match) { return $r } }
    $script:FixtureUnmatched.Add($line)
    return [pscustomobject]@{ error = "ERROR: fixture has no response for: az $line" }
}

function Invoke-AzJson {
    <# Runs an allowlisted az command with -o json and returns the parsed object. #>
    param([Parameter(Mandatory)][string[]]$AzArgs)
    Assert-AzReadOnly -AzArgs $AzArgs
    if ($script:Fixture) {
        $r = Get-FixtureResponse $AzArgs
        if ($r.PSObject.Properties['error'] -and $r.error) {
            $verb = (@($AzArgs | Where-Object { -not $_.StartsWith('-') } | Select-Object -First 3)) -join ' '
            throw (New-AzCallError -StdErr $r.error -Verb $verb)
        }
        if ([string]::IsNullOrWhiteSpace($r.bodyJson)) { return $null }
        return ($r.bodyJson | ConvertFrom-Json -Depth 50 -NoEnumerate)
    }
    Initialize-AzCli
    $all = @($AzArgs) + @('-o', 'json', '--only-show-errors')
    $raw = & $script:AzExe @script:AzPrefix @all 2>&1
    $exit = $LASTEXITCODE
    $stdout = ($raw | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] }) -join "`n"
    $stderr = ($raw | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { $_.ToString() }) -join "`n"
    if ($exit -ne 0) {
        $verb = (@($AzArgs | Where-Object { -not $_.StartsWith('-') } | Select-Object -First 3)) -join ' '
        throw (New-AzCallError -StdErr $stderr -Verb $verb)
    }
    if ([string]::IsNullOrWhiteSpace($stdout)) { return $null }
    return ($stdout | ConvertFrom-Json -Depth 50 -NoEnumerate)
}

# ------------------------------------------------------------------ secrets
$script:CredentialKeep = @('keyId', 'displayName', 'startDateTime', 'endDateTime', 'type', 'usage')
$script:SecretProps = @('hint', 'secretText', 'key', 'customKeyIdentifier', 'password', 'value_secret')

function Protect-GraphObject {
    <# Removes credential values; keeps only metadata on passwordCredentials/keyCredentials. #>
    param($InputObject)
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IEnumerable] -and $InputObject -isnot [string] -and $InputObject -isnot [System.Management.Automation.PSCustomObject]) {
        return , @($InputObject | ForEach-Object { Protect-GraphObject $_ })
    }
    if ($InputObject -isnot [System.Management.Automation.PSCustomObject]) { return $InputObject }
    $clean = [ordered]@{}
    foreach ($p in $InputObject.PSObject.Properties) {
        if ($p.Name -in $script:SecretProps) { continue }
        if ($p.Name -in @('passwordCredentials', 'keyCredentials')) {
            $clean[$p.Name] = @($p.Value | Where-Object { $_ } | ForEach-Object {
                    $c = $_; $o = [ordered]@{}
                    foreach ($k in $script:CredentialKeep) { if ($c.PSObject.Properties[$k]) { $o[$k] = $c.$k } }
                    [pscustomobject]$o
                })
            continue
        }
        $clean[$p.Name] = Protect-GraphObject $p.Value
    }
    return [pscustomobject]$clean
}

# ------------------------------------------------------------------ Graph GET
function Invoke-GraphGet {
    <#
    .SYNOPSIS GET a Microsoft Graph URL (relative like '/v1.0/users?$select=id' or absolute).
    .PARAMETER All  Follow @odata.nextLink and return the concatenated 'value' array.
    #>
    param(
        [Parameter(Mandatory)][string]$Uri,
        [switch]$All,
        [switch]$Eventual
    )
    $url = if ($Uri -match '^https://') { $Uri } else { 'https://graph.microsoft.com' + $Uri }
    $results = [System.Collections.Generic.List[object]]::new()
    while ($url) {
        $args2 = @('rest', '--method', 'GET', '--url', $url)
        if ($Eventual) { $args2 += @('--headers', 'ConsistencyLevel=eventual') }
        $resp = Invoke-AzJson -AzArgs $args2
        if (-not $All) { return (Protect-GraphObject $resp) }
        if ($resp.PSObject.Properties['value']) { foreach ($v in $resp.value) { $results.Add((Protect-GraphObject $v)) } }
        $url = if ($resp.PSObject.Properties['@odata.nextLink']) { $resp.'@odata.nextLink' } else { $null }
    }
    return , $results.ToArray()
}

# ------------------------------------------------------------------ Resource Graph
function Read-KqlFile {
    param([Parameter(Mandatory)][string]$Path)
    $lines = Get-Content -LiteralPath $Path | Where-Object { $_.Trim() -notmatch '^//' -and $_.Trim() }
    return ($lines | ForEach-Object { $_.Trim() }) -join ' '
}

function Invoke-ArgQuery {
    <# Runs a KQL string against Resource Graph with paging. ScopeArgs e.g. @('--management-groups','<id>'). #>
    param(
        [Parameter(Mandatory)][string]$Query,
        [Parameter(Mandatory)][string[]]$ScopeArgs
    )
    $rows = [System.Collections.Generic.List[object]]::new()
    $skip = $null
    do {
        $a = @('graph', 'query', '-q', $Query, '--first', '1000') + $ScopeArgs
        if ($skip) { $a += @('--skip-token', $skip) }
        $resp = Invoke-AzJson -AzArgs $a
        foreach ($r in @($resp.data)) { if ($null -ne $r) { $rows.Add($r) } }
        $skip = if ($resp.PSObject.Properties['skip_token']) { $resp.skip_token } else { $null }
    } while ($skip)
    return , $rows.ToArray()
}

# ------------------------------------------------------------------ dates
function ConvertTo-UtcOffset {
    <# ConvertFrom-Json turns ISO strings into DateTime (local kind); normalise everything to UTC DateTimeOffset. #>
    param($Value)
    if ($null -eq $Value -or "$Value" -eq '') { return $null }
    if ($Value -is [DateTimeOffset]) { return $Value.ToUniversalTime() }
    if ($Value -is [datetime]) { return [DateTimeOffset]::new($Value.ToUniversalTime()) }
    return [DateTimeOffset]::Parse([string]$Value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal).ToUniversalTime()
}

# ------------------------------------------------------------------ error classification
function Get-NotAssessedReason {
    <# Maps an az/Graph error to 'missing permission: X' / 'missing licence: X', or $null if it is a real error. #>
    param([Parameter(Mandatory)]$Exception, [Parameter(Mandatory)][string]$Permission)
    $code = [string]$Exception.Data['Code']; $status = [string]$Exception.Data['Status']
    if ($code -eq 'Authentication_RequestFromNonPremiumTenantOrB2CTenant') { return 'missing licence: Entra ID P1 or P2' }
    if ($code -in @('Authorization_RequestDenied', 'Forbidden', 'AuthorizationFailed', 'Authorization_IdentityNotFound') -or $status -eq 'Forbidden' -or $status -eq 'Unauthorized') {
        return "missing permission: $Permission"
    }
    return $null
}

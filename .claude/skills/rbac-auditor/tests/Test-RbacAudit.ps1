#Requires -Version 7.0
<#
.SYNOPSIS
  Offline tests for rbac-auditor. No Azure calls: every az / Graph response comes from a synthetic tenant
  built here and served through the runner's fixture mode (-FixtureDir). The read-only allowlist still
  runs on every call, and any call the fixture can't answer fails the test.

.EXAMPLE
  pwsh ./.claude/skills/rbac-auditor/tests/Test-RbacAudit.ps1
#>
[CmdletBinding()]
param([switch]$KeepOutput)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$SkillRoot = Split-Path $PSScriptRoot
$Runner = Join-Path $SkillRoot 'scripts/Invoke-RbacAudit.ps1'
$Work = Join-Path ([IO.Path]::GetTempPath()) "rbac-auditor-tests-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
New-Item -ItemType Directory -Path $Work | Out-Null

$script:Failures = [System.Collections.Generic.List[string]]::new()
$script:Passed = 0
function Assert-True([bool]$Condition, [string]$Message) {
    if ($Condition) { $script:Passed++ } else { $script:Failures.Add($Message); Write-Host "  FAIL: $Message" -ForegroundColor Red }
}
function Assert-Equal($Expected, $Actual, [string]$Message) {
    Assert-True ("$Expected" -ceq "$Actual") "$Message (expected '$Expected', got '$Actual')"
}

# ============================================================== synthetic tenant
$Clock = '2026-11-20T12:00:00Z'
$NowT = [DateTimeOffset]::Parse($Clock)
function Days([int]$n) { $NowT.AddDays($n).UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ') }

$T = 'aaaaaaaa-0000-0000-0000-000000000001'          # tenant id = tenant root management group name
$OtherT = 'bbbbbbbb-0000-0000-0000-000000000002'
$S1 = '11111111-0000-0000-0000-000000000001'
$S2 = '22222222-0000-0000-0000-000000000002'          # in another tenant
$MgRoot = "/providers/Microsoft.Management/managementGroups/$T"
$MgPlat = '/providers/Microsoft.Management/managementGroups/mg-platform'
$Rg = "/subscriptions/$S1/resourceGroups/rg-app"

$Role = @{
    Owner = '8e3af657-a8ff-443c-a75c-2fe8c4bcb635'; Contributor = 'b24988ac-6180-42a0-ab88-20f7382dd24c'
    UAA = '18d7d88d-d35e-4fb5-a5c3-7773c20a72d9'; Reader = 'acdd72a7-3385-48ef-bd42-f606fba81ae7'
}
$RoleLabel = @{ $Role.Owner = 'Owner'; $Role.Contributor = 'Contributor'; $Role.UAA = 'User Access Administrator'; $Role.Reader = 'Reader' }

# Principals. Graph = what GET /directoryObjects/{id} returns ($null = 404, deleted).
$P = [ordered]@{
    alice = @{ Id = 'a0000000-0000-0000-0000-00000000a11c'; Graph = @{ '@odata.type' = '#microsoft.graph.user'; displayName = 'Alice Admin'; userPrincipalName = 'alice@contoso.test'; userType = 'Member' }; LastSignIn = (Days -10) }
    bob   = @{ Id = 'b0000000-0000-0000-0000-000000000b0b'; Graph = @{ '@odata.type' = '#microsoft.graph.user'; displayName = 'Bob Reader'; userPrincipalName = 'bob@contoso.test'; userType = 'Member' }; LastSignIn = (Days -200) }
    eve   = @{ Id = 'e0000000-0000-0000-0000-000000000e0e'; Graph = @{ '@odata.type' = '#microsoft.graph.user'; displayName = 'Eve Guest'; userPrincipalName = 'eve_fabrikam.test#EXT#@contoso.test'; userType = 'Guest' }; LastSignIn = $null }
    admin = @{ Id = 'ad000000-0000-0000-0000-0000000000ad'; Graph = @{ '@odata.type' = '#microsoft.graph.user'; displayName = 'Global Admin'; userPrincipalName = 'ga@contoso.test'; userType = 'Member' }; LastSignIn = (Days -1) }
    bg    = @{ Id = 'b9000000-0000-0000-0000-0000000000b9'; Graph = @{ '@odata.type' = '#microsoft.graph.user'; displayName = 'Break Glass'; userPrincipalName = 'bg@contoso.test'; userType = 'Member' }; LastSignIn = (Days -40) }
    ops   = @{ Id = '09000000-0000-0000-0000-000000000009'; Graph = @{ '@odata.type' = '#microsoft.graph.group'; displayName = 'Platform Ops' }; Members = 3 }
    sp    = @{ Id = '5a000000-0000-0000-0000-00000000005a'; Graph = @{ '@odata.type' = '#microsoft.graph.servicePrincipal'; displayName = 'deploy-pipeline'; servicePrincipalType = 'Application'; appId = 'app00000-0000-0000-0000-0000000000a1' }; SpLastSignIn = (Days -5) }
    mi    = @{ Id = '3a000000-0000-0000-0000-00000000003a'; Graph = @{ '@odata.type' = '#microsoft.graph.servicePrincipal'; displayName = 'func-orders'; servicePrincipalType = 'ManagedIdentity'; appId = 'app00000-0000-0000-0000-0000000000a2' } }
    gone  = @{ Id = 'de000000-0000-0000-0000-0000000000de'; Graph = $null }
    gone2 = @{ Id = 'd2000000-0000-0000-0000-0000000000d2'; Graph = $null }
}

# Assignments. Arm = only visible through `az role assignment list` (root / management group scope).
$Assignments = @(
    @{ Key = 'a1'; Who = 'alice'; Type = 'User'; Role = $Role.Owner; Scope = "/subscriptions/$S1" }
    @{ Key = 'a2'; Who = 'bob'; Type = 'User'; Role = $Role.Reader; Scope = $Rg }
    @{ Key = 'a3'; Who = 'eve'; Type = 'User'; Role = $Role.UAA; Scope = "/subscriptions/$S1" }
    @{ Key = 'a4'; Who = 'sp'; Type = 'ServicePrincipal'; Role = $Role.Owner; Scope = "/subscriptions/$S1" }
    @{ Key = 'a5'; Who = 'mi'; Type = 'ServicePrincipal'; Role = $Role.UAA; Scope = $Rg }
    @{ Key = 'a6'; Who = 'gone'; Type = 'User'; Role = $Role.Contributor; Scope = "/subscriptions/$S1" }
    @{ Key = 'a7'; Who = 'gone2'; Type = 'Unknown'; Role = $Role.Reader; Scope = $Rg }
    @{ Key = 'm1'; Who = 'admin'; Type = 'User'; Role = $Role.UAA; Scope = '/'; Arm = $true }
    @{ Key = 'm2'; Who = 'bg'; Type = 'User'; Role = $Role.Owner; Scope = $MgRoot; Arm = $true }
    @{ Key = 'm3'; Who = 'ops'; Type = 'Group'; Role = $Role.Owner; Scope = $MgPlat; Arm = $true }
)
function Get-AssignmentId($a) {
    $g = '{0}000000-0000-0000-0000-000000000000' -f $a.Key
    $prefix = if ($a.Scope -eq '/') { '' } else { $a.Scope }
    "$prefix/providers/Microsoft.Authorization/roleAssignments/$g"
}
function Get-ScopeLevel([string]$s) {
    if ($s -eq '/') { 'Root' } elseif ($s -match '(?i)managementgroups/[^/]+$') { 'ManagementGroup' }
    elseif ($s -match '(?i)^/subscriptions/[^/]+$') { 'Subscription' } elseif ($s -match '(?i)resourcegroups/[^/]+$') { 'ResourceGroup' } else { 'Resource' }
}
function ConvertTo-ArgRow($a) {
    [ordered]@{
        assignmentId = (Get-AssignmentId $a).ToLowerInvariant(); principalId = $P[$a.Who].Id; principalType = $a.Type
        roleGuid = $a.Role; roleName = ''; scope = $a.Scope; scopeLevel = (Get-ScopeLevel $a.Scope)
        subscriptionId = $S1; createdOn = (Days -100); unknownType = ($a.Type -eq 'Unknown')
    }
}
function ConvertTo-ArmRow($a) {
    [ordered]@{
        id = Get-AssignmentId $a; principalId = $P[$a.Who].Id; principalType = $a.Type; scope = $a.Scope
        roleDefinitionId = "/providers/Microsoft.Authorization/roleDefinitions/$($a.Role)"; roleDefinitionName = $RoleLabel[$a.Role]
        createdOn = (Days -100)
    }
}
$ArgAssign = @($Assignments | Where-Object { -not $_['Arm'] } | ForEach-Object { ConvertTo-ArgRow $_ })
$Priv = @($Role.Owner, $Role.Contributor, $Role.UAA)
# Emulate each query's filter, so every query returns what it would on this tenant.
$ArgFor = @{
    '01' = @($ArgAssign | Where-Object { $_.roleGuid -in $Priv -and $_.scopeLevel -in 'Root', 'ManagementGroup', 'Subscription' })
    '02' = @($ArgAssign | Where-Object { $_.principalType -eq 'User' })
    '03' = @($ArgAssign | Where-Object { $_.principalType -in 'User', 'ForeignGroup' })
    '04' = $ArgAssign
    '05' = @($ArgAssign | Where-Object { $_.principalType -eq 'ServicePrincipal' -and $_.roleGuid -in $Role.Owner, $Role.UAA })
}

function Lit([string]$s) { [regex]::Escape($s) }
function Body($obj) { ConvertTo-Json -InputObject $obj -Depth 30 -Compress }
function Rsp([string]$Match, $Obj) { [ordered]@{ match = $Match; bodyJson = (Body $Obj) } }
function Err([string]$Match, [string]$StdErr) { [ordered]@{ match = $Match; error = $StdErr } }
function Arg($rows, [string]$skip) { $o = [ordered]@{ count = @($rows).Count; data = @($rows) }; if ($skip) { $o.skip_token = $skip }; $o }
function GraphErr([string]$status, [string]$code) { "ERROR: $status({`"error`":{`"code`":`"$code`",`"message`":`"synthetic $code`"}})" }

function New-BaseResponses {
    $r = [System.Collections.Generic.List[object]]::new()
    $r.Add((Rsp '^account show' @{ tenantId = $T; user = @{ name = 'auditor@contoso.test'; type = 'user' } }))
    $r.Add((Rsp '^account list' @(
                @{ id = $S1; name = 'sub-prod'; tenantId = $T }
                @{ id = $S2; name = 'sub-other'; tenantId = $OtherT })))
    $r.Add((Rsp (Lit '/v1.0/organization?') @{ value = @(@{ id = $T; displayName = 'Contoso Test' }) }))
    # Resource Graph: containers, management groups, custom role names, per-check queries (04 paged)
    $r.Add((Rsp ('^graph query .*' + (Lit 'subName = name')) (Arg @(
                    @{ type = 'microsoft.resources/subscriptions'; name = $S1; subscriptionId = $S1; subName = 'sub-prod'; displayName = ''; chain = '' }
                    @{ type = 'microsoft.management/managementgroups'; name = 'mg-platform'; subscriptionId = ''; subName = 'mg-platform'; displayName = 'Platform'; chain = '' }))))
    $r.Add((Rsp ('^graph query .*' + (Lit '| project name, chain')) (Arg @(
                    @{ name = $T; chain = '[]' }
                    @{ name = 'mg-platform'; chain = "[{`"displayName`":`"Tenant Root Group`",`"name`":`"$T`"}]" }
                    @{ name = 'mg-elsewhere'; chain = '[{"name":"unrelated"}]' }))))
    $r.Add((Rsp ('^graph query .*' + (Lit 'project roleGuid = tolower(name), roleName')) (Arg @(
                    @{ roleGuid = 'c0000000-0000-0000-0000-00000000c001'; roleName = 'Super Role' }))))
    $r.Add((Rsp ('^graph query .*wildcardActions') (Arg @(
                    @{ roleDefinitionId = 'x1'; roleGuid = 'c0000000-0000-0000-0000-00000000c001'; roleName = 'Super Role'; assignableScopes = "[`"/subscriptions/$S1`"]"; wildcardActions = @('*') }
                    @{ roleDefinitionId = 'x2'; roleGuid = 'c0000000-0000-0000-0000-00000000c002'; roleName = 'Access Manager'; assignableScopes = "[`"/subscriptions/$S1`"]"; wildcardActions = @('Microsoft.Authorization/*') }
                    @{ roleDefinitionId = 'x3'; roleGuid = 'c0000000-0000-0000-0000-00000000c003'; roleName = 'Storage Reader Plus'; assignableScopes = "[`"/subscriptions/$S1`"]"; wildcardActions = @('Microsoft.Storage/*/read') }))))
    $r.Add((Rsp ('^graph query .*roleeligibilityschedule') (Arg @())))
    $r.Add((Rsp ('^graph query .*' + (Lit 'where scopeLevel in')) (Arg $ArgFor['01'])))
    $r.Add((Rsp ('^graph query .*' + (Lit "=~ 'ServicePrincipal'")) (Arg $ArgFor['05'])))
    $r.Add((Rsp ('^graph query .*' + (Lit "in~ ('User', 'ForeignGroup')")) (Arg $ArgFor['03'])))
    $r.Add((Rsp ('^graph query .*' + (Lit "principalType) =~ 'User'")) (Arg $ArgFor['02'])))
    $r.Add((Rsp ('^graph query .*unknownType = .*--skip-token tok-04') (Arg @($ArgFor['04'] | Select-Object -Skip 4))))
    $r.Add((Rsp ('^graph query .*unknownType = ') (Arg @($ArgFor['04'] | Select-Object -First 4) 'tok-04')))
    $r.Add((Rsp '^role definition list' @(@{ id = $Role.Reader; n = 'Reader' }, @{ id = $Role.Owner; n = 'Owner' })))
    # ARM assignment lists. Each includes rows the runner must drop (other scopes).
    $arm = @($Assignments | ForEach-Object { ConvertTo-ArmRow $_ })
    $r.Add((Rsp ('^role assignment list --scope /subscriptions/' + $S1 + ' ') $arm))
    $r.Add((Rsp ('^role assignment list --scope / ') $arm))
    $r.Add((Rsp ('^role assignment list --scope ' + (Lit $MgRoot) + ' ') $arm))
    $r.Add((Rsp ('^role assignment list --scope ' + (Lit $MgPlat) + ' ') $arm))
    # Graph principals
    foreach ($k in $P.Keys) {
        $u = '^rest .*' + (Lit "/v1.0/directoryObjects/$($P[$k].Id)?")
        if ($null -eq $P[$k].Graph) { $r.Add((Err $u (GraphErr 'Not Found' 'Request_ResourceNotFound'))); continue }
        $g = [ordered]@{ id = $P[$k].Id } + $P[$k].Graph
        $r.Add((Rsp $u $g))
        if ($P[$k].Contains('Members')) {
            $r.Add((Rsp ('^rest .*' + (Lit "/v1.0/groups/$($P[$k].Id)/transitiveMembers")) @{ value = @(1..$P[$k].Members | ForEach-Object { @{ id = "m$_" } }) }))
        }
        if ($P[$k].Graph['@odata.type'] -eq '#microsoft.graph.user') {
            $last = $P[$k].LastSignIn
            $sia = if ($last) { @{ lastSignInDateTime = $last; lastNonInteractiveSignInDateTime = $null } } else { $null }
            $r.Add((Rsp ('^rest .*' + (Lit "/v1.0/users/$($P[$k].Id)?")) @{ id = $P[$k].Id; signInActivity = $sia }))
        }
    }
    # App credentials (check 7). Secret values are in the response on purpose: the runner must strip them.
    $r.Add((Rsp ('^rest .*' + (Lit '/v1.0/applications?$skiptoken=page2')) @{ value = @(
                    @{ id = 'ap000000-0000-0000-0000-000000000002'; appId = 'app00000-0000-0000-0000-0000000000b2'; displayName = 'reports-job'
                        passwordCredentials = @(@{ keyId = 'k4'; displayName = 'rotating'; endDateTime = (Days 20); hint = 'Zq9'; secretText = 'SUPERSECRET-VALUE-2' })
                        keyCredentials = @(@{ keyId = 'k5'; displayName = 'nodate'; endDateTime = $null; key = 'TUlJQ0NFUlQ=' }) }) }))
    $r.Add((Rsp ('^rest .*' + (Lit '/v1.0/applications?')) @{
                value = @(@{ id = 'ap000000-0000-0000-0000-000000000001'; appId = 'app00000-0000-0000-0000-0000000000b1'; displayName = 'billing-api'
                        passwordCredentials = @(
                            @{ keyId = 'k1'; displayName = 'old'; endDateTime = (Days -20); hint = 'Xy7'; secretText = 'SUPERSECRET-VALUE-1' }
                            @{ keyId = 'k2'; displayName = 'current'; endDateTime = (Days 200); hint = 'Ab1' })
                        keyCredentials = @(@{ keyId = 'k3'; displayName = 'signing'; endDateTime = (Days 3); customKeyIdentifier = 'QUJD'; key = 'TUlJQ0NFUlQ=' }) })
                '@odata.nextLink' = 'https://graph.microsoft.com/v1.0/applications?$skiptoken=page2'
            }))
    $r.Add((Rsp ('^rest .*' + (Lit '/v1.0/subscribedSkus?')) @{ value = @(@{ skuPartNumber = 'ENTERPRISEPACK'; capabilityStatus = 'Enabled'; servicePlans = @(@{ servicePlanName = 'EXCHANGE_S_ENTERPRISE' }) }) }))
    $r.Add((Rsp ('^rest .*' + (Lit '/v1.0/users?$select=id,signInActivity&$top=1')) @{ value = @(@{ id = 'x' }) }))
    $r.Add((Rsp ('^rest .*' + (Lit '/beta/reports/servicePrincipalSignInActivities')) @{ value = @(
                    @{ appId = $P.sp.Graph.appId; lastSignInActivity = @{ lastSignInDateTime = $P.sp.SpLastSignIn } }) }))
    Write-Output -NoEnumerate $r   # keep the List (callers Insert into it)
}

function Invoke-Scenario {
    param([string]$Name, $Responses, [string[]]$RunArgs = @(), [string]$Exclusions)
    $dir = Join-Path $Work $Name
    $out = Join-Path $dir 'out'
    New-Item -ItemType Directory -Path $out -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $dir 'responses.json') -Value (ConvertTo-Json -InputObject ([object[]]$Responses.ToArray()) -Depth 5) -Encoding utf8
    Set-Content -LiteralPath (Join-Path $dir 'clock.json') -Value (@{ now = $Clock } | ConvertTo-Json) -Encoding utf8
    $exPath = Join-Path $dir 'exclusions.yaml'
    Set-Content -LiteralPath $exPath -Value $(if ($Exclusions) { $Exclusions } else { 'exclusions:' }) -Encoding utf8
    $log = & pwsh -NoProfile -File $Runner -FixtureDir $dir -OutDir $out -ExclusionsPath $exPath @RunArgs 2>&1
    $res = [pscustomobject]@{ Exit = $LASTEXITCODE; Log = ($log | Out-String); Findings = @(); Status = @{}; Md = ''; Csv = ''; Unmatched = @() }
    $md = Get-ChildItem $out -Filter 'rbac-audit-*.md' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($md) {
        $res.Md = Get-Content -LiteralPath $md.FullName -Raw
        $csv = [IO.Path]::ChangeExtension($md.FullName, '.csv')
        $res.Csv = Get-Content -LiteralPath $csv -Raw
        $res.Findings = @(Import-Csv -LiteralPath $csv)
        foreach ($line in $res.Md -split "`r?`n") { if ($line -match '^\| (\d) \| .+? \| (.+) \| (\d+) \|$') { $res.Status[[int]$Matches[1]] = $Matches[2] } }
        $um = Join-Path $out 'fixture-unmatched.log'
        if (Test-Path $um) { $res.Unmatched = @(Get-Content -LiteralPath $um | Where-Object { $_ }) }
    }
    return $res
}

function Get-FindingSet($res, [switch]$IncludeExcluded) {
    @($res.Findings | Where-Object { $IncludeExcluded -or $_.Excluded -ne 'True' } | ForEach-Object { "$($_.Check)|$($_.Principal)|$($_.Risk)" } | Sort-Object)
}
function Assert-FindingSet($res, [string[]]$Expected, [string]$Label, [int[]]$Checks) {
    $got = @(Get-FindingSet $res | Where-Object { -not $Checks -or [int]($_ -split '\|')[0] -in $Checks })
    $exp = @($Expected | Sort-Object)
    $missing = @($exp | Where-Object { $_ -notin $got }); $extra = @($got | Where-Object { $_ -notin $exp })
    Assert-True (-not $missing) "${Label}: missing findings: $($missing -join '; ')"
    Assert-True (-not $extra) "${Label}: unexpected findings: $($extra -join '; ')"
}
function Assert-Clean($res, [string]$Label) {
    Assert-Equal 0 $res.Exit "${Label}: runner exit code. Log:`n$($res.Log)"
    Assert-True ($res.Md -ne '') "${Label}: report written"
    Assert-True (-not $res.Unmatched) "${Label}: az calls with no fixture response: $($res.Unmatched -join ' || ')"
}

# ============================================================== 1. unit: allowlist and secret stripping
Write-Host '[1] allowlist and secret stripping'
. (Join-Path $SkillRoot 'scripts/AzReadOnly.ps1')
function Test-Blocked([string[]]$a) { try { Assert-AzReadOnly -AzArgs $a; $false } catch { $_.Exception.Message -like 'Blocked:*' } }
# Write verbs are assembled from parts so this file's text never holds a full write command line.
$w = @{ c = 'cre' + 'ate'; d = 'del' + 'ete' }
foreach ($case in @(
        , @('role', 'assignment', $w.c, '--role', 'Owner')
        , @('role', 'definition', $w.d, '-n', 'x')
        , @('ad', 'app', 'credential', 'reset', '--id', 'x')
        , @('keyvault', 'secret', 'show', '--name', 'x')
        , @('rest', '--method', 'POST', '--url', 'https://graph.microsoft.com/v1.0/users')
        , @('rest', '--method', 'get', '--url', 'https://graph.microsoft.com/v1.0/users')
        , @('rest', '--url', 'https://graph.microsoft.com/v1.0/users')
        , @('rest', '--method', 'GET', '--url', 'https://management.azure.com/subscriptions')
        , @('rest', '--method', 'GET', '--url', 'https://graph.microsoft.com.evil.test/v1.0/users')
        , @('rest', '--method', 'GET', '--url', 'https://graph.microsoft.com/v1.0/users', '--body', '{}'))) {
    Assert-True (Test-Blocked $case) "allowlist blocks: az $($case -join ' ')"
}
foreach ($case in @(
        , @('graph', 'query', '-q', 'x')
        , @('role', 'assignment', 'list', '--scope', '/')
        , @('ad', 'sp', 'show', '--id', 'x')
        , @('account', 'management-group', 'list')
        , @('rest', '--method', 'GET', '--url', 'https://graph.microsoft.com/v1.0/users'))) {
    Assert-True (-not (Test-Blocked $case)) "allowlist allows: az $($case -join ' ')"
}
$dirty = '{"id":"1","hint":"Xy7","secretText":"S3CRET","passwordCredentials":[{"keyId":"k","endDateTime":"2026-01-01T00:00:00Z","hint":"Xy7","secretText":"S3CRET"}],"keyCredentials":[{"keyId":"c","key":"QUJD","customKeyIdentifier":"QUJD"}],"nested":{"value_secret":"S3CRET","ok":1}}' | ConvertFrom-Json
$clean = Protect-GraphObject $dirty | ConvertTo-Json -Depth 10 -Compress
Assert-True ($clean -notmatch 'S3CRET|Xy7|QUJD') "Protect-GraphObject strips secret values (got $clean)"
Assert-True ($clean -match '"keyId":"k"' -and $clean -match '"ok":1') 'Protect-GraphObject keeps metadata'

# ============================================================== 2. base tenant
Write-Host '[2] base tenant (no Entra ID P2)'
$exYaml = @"
exclusions:
  - principalId: $($P.bg.Id)
    displayName: Break Glass
    reason: Emergency access account
    approvedBy: Security team
    reviewDate: 2027-05-31
    checks: [1, 2]
  - principalId: $($P.alice.Id)
    displayName: Alice Admin
    reason: Old approval
    approvedBy: Security team
    reviewDate: 2026-01-01
"@
$base = Invoke-Scenario -Name 'base' -Responses (New-BaseResponses) -Exclusions $exYaml
Assert-Clean $base 'base'
$expectBase = @(
    '1|Alice Admin|high', '1|Eve Guest|high', '1|deploy-pipeline|high', '1|(deleted principal)|high'
    '1|Platform Ops|critical', '1|Global Admin|critical'
    '2|Alice Admin|medium', '2|Eve Guest|medium', '2|Bob Reader|low', '2|Global Admin|medium'
    '3|Eve Guest|critical'
    '4|(deleted principal)|high', '4|(deleted principal)|low'
    '5|deploy-pipeline|critical', '5|func-orders|high'
    '6|Super Role|critical', '6|Access Manager|high', '6|Storage Reader Plus|medium'
    '7|billing-api|low', '7|billing-api|high', '7|reports-job|medium'
    '9|Bob Reader|medium', '9|Eve Guest|medium', '9|func-orders|medium'
)
Assert-FindingSet $base $expectBase 'base'
foreach ($c in 1..7 + 9) { Assert-True ($base.Status[$c] -like 'ran*') "base: check $c ran (status '$($base.Status[$c])')" }
Assert-True ($base.Status[8] -like 'not assessed (missing licence: Entra ID P2)*') "base: check 8 needs P2 (status '$($base.Status[8])')"
Assert-True ($base.Status[7] -like '*2 app registrations scanned*') "base: check 7 follows Graph paging (status '$($base.Status[7])')"
# Exclusions: the valid one suppresses break-glass in checks 1 and 2 only; the expired one is flagged, not applied.
$bgEx = @($base.Findings | Where-Object { $_.Principal -eq 'Break Glass' })
Assert-Equal '1,2' (($bgEx | Where-Object Excluded -eq 'True' | ForEach-Object Check | Sort-Object) -join ',') 'base: break-glass excluded from checks 1 and 2'
Assert-True (-not ($bgEx | Where-Object Excluded -ne 'True')) 'base: break-glass has no active findings'
Assert-True ($base.Md -match 'review date 2026-01-01 has passed') 'base: expired exclusion flagged'
Assert-True (-not ($base.Findings | Where-Object { $_.Principal -eq 'Alice Admin' -and $_.Excluded -eq 'True' })) 'base: expired exclusion not applied'
# Specific behaviour
$root = $base.Findings | Where-Object { $_.Check -eq '1' -and $_.Principal -eq 'Global Admin' }
Assert-True ($root.Reason -match 'Elevate access') 'base: root UAA explained as Elevate access'
$ops = $base.Findings | Where-Object { $_.Check -eq '1' -and $_.Principal -eq 'Platform Ops' }
Assert-True ($ops.Reason -match '3 transitive member') 'base: group size in check 1 reason'
Assert-Equal 'group' $ops.AssignmentType 'base: group assignment type'
$expired = $base.Findings | Where-Object { $_.Check -eq '7' -and $_.Role -match "'old'" }
Assert-Equal 'low' $expired.Risk 'base: an expired secret is low risk (it grants no access)'
Assert-True ($expired.Reason -match '20 days ago') "base: expired secret age (got '$($expired.Reason)')"
Assert-True (-not ($base.Findings | Where-Object { $_.Role -match "'current'|'nodate'" })) 'base: secrets far from expiry or without an end date are not flagged'
Assert-True ($base.Md + $base.Csv -notmatch 'SUPERSECRET|Xy7|Zq9|Ab1|QUJD|TUlJQ0NFUlQ=') 'base: no secret values in the report or CSV'
Assert-True ($base.Md -notmatch "sub-other|$OtherT|Not covered") 'base: other tenants are left out of the report by default'
$shown = Invoke-Scenario -Name 'other-tenants-shown' -Responses (New-BaseResponses) -RunArgs @('-Checks', '7', '-ShowOtherTenants')
Assert-Clean $shown 'other-tenants-shown'
Assert-True ($shown.Md -match 'Not covered \(other tenants\):.*sub-other') 'other-tenants-shown: -ShowOtherTenants lists them as not covered'
$crit = @($base.Findings | Where-Object { $_.Excluded -ne 'True' -and $_.Risk -eq 'critical' })
Assert-True (-not ($crit | Where-Object Check -eq '7')) 'base: no credential finding is critical'

# ============================================================== 3. P2 tenant with PIM data
Write-Host '[3] Entra ID P2 tenant with PIM schedules'
$pim = New-BaseResponses
$pim.Insert(0, (Rsp ('^rest .*' + (Lit '/v1.0/subscribedSkus?')) @{ value = @(@{ skuPartNumber = 'AAD_PREMIUM_P2'; capabilityStatus = 'Enabled'; servicePlans = @(@{ servicePlanName = 'AAD_PREMIUM_P2' }, @{ servicePlanName = 'AAD_PREMIUM' }) }) }))
$pim.Insert(0, (Rsp ('^graph query .*roleeligibilityschedule') (Arg @(
                @{ type = 'microsoft.authorization/roleassignmentscheduleinstances'; n = 3 }
                @{ type = 'microsoft.authorization/roleeligibilityscheduleinstances'; n = 2 }))))
function Get-Aid([string]$key) { (Get-AssignmentId ($Assignments | Where-Object { $_.Key -eq $key })).ToLowerInvariant() }
$pim.Insert(0, (Rsp ('^graph query .*originRoleAssignmentId') (Arg @(
                @{ origin = (Get-Aid 'a1'); assignmentType = 'Activated'; endDateTime = (Days 0) }       # alice: just-in-time
                @{ origin = (Get-Aid 'a4'); assignmentType = 'Assigned'; endDateTime = (Days 30) }      # sp: time-bound
                @{ origin = (Get-Aid 'a3'); assignmentType = 'Assigned'; endDateTime = '' }))))         # eve: permanent
$pimRes = Invoke-Scenario -Name 'pim' -Responses $pim -Exclusions $exYaml
Assert-Clean $pimRes 'pim'
Assert-True ($pimRes.Status[8] -like 'ran*') "pim: check 8 ran (status '$($pimRes.Status[8])')"
# Standing privileged access: everything privileged without a PIM end date or activation, including
# check 5's resource-group-scope identities. Deleted principals belong to check 4.
Assert-FindingSet $pimRes @('8|Eve Guest|high', '8|Global Admin|high', '8|Platform Ops|high', '8|Break Glass|high', '8|func-orders|high') 'pim' -Checks 8
Assert-FindingSet $pimRes ($expectBase | Where-Object { -not $_.StartsWith('8|') }) 'pim (other checks unchanged)' -Checks 1, 2, 3, 4, 5, 6, 7, 9

# ============================================================== 4. restricted login
Write-Host '[4] login without directory, app, audit log or Resource Graph access'
$deny = New-BaseResponses
$denied = GraphErr 'Forbidden' 'Authorization_RequestDenied'
foreach ($m in @((Lit '/v1.0/directoryObjects/'), (Lit '/v1.0/applications?'), (Lit '/v1.0/subscribedSkus?'), (Lit '/beta/reports/servicePrincipalSignInActivities'))) { $deny.Insert(0, (Err ('^rest .*' + $m) $denied)) }
$deny.Insert(0, (Err ('^rest .*' + (Lit '/v1.0/users?$select=id,signInActivity&$top=1')) (GraphErr 'Forbidden' 'Authentication_RequestFromNonPremiumTenantOrB2CTenant')))
$deny.Insert(0, (Err '^graph query .*wildcardActions' "ERROR: (AuthorizationFailed) The client 'auditor@contoso.test' does not have authorization to perform action 'Microsoft.ResourceGraph/resources/read'."))
$denyRes = Invoke-Scenario -Name 'restricted' -Responses $deny
Assert-Equal 0 $denyRes.Exit "restricted: runner still completes. Log:`n$($denyRes.Log)"
$expectStatus = @{
    3 = 'not assessed (missing permission: Directory.Read.All)'
    4 = 'partial (only assignments with principal type Unknown; the rest not assessed (missing permission: Directory.Read.All))'
    6 = 'not assessed (missing permission: Reader on the audited scope (Resource Graph))'
    7 = 'not assessed (missing permission: Application.Read.All)'
    9 = 'not assessed (users: not assessed (missing licence: Entra ID P1 or P2); service principals: not assessed (missing permission: AuditLog.Read.All))'
}
foreach ($c in $expectStatus.Keys) { Assert-Equal $expectStatus[$c] $denyRes.Status[$c] "restricted: check $c status" }
foreach ($c in 1, 2, 5) { Assert-Equal 'ran' $denyRes.Status[$c] "restricted: check $c still runs" }
Assert-True (@($denyRes.Findings | Where-Object { $_.Check -eq '1' -and $_.Principal -eq '(unresolved)' }).Count -gt 0) 'restricted: unresolved principals still reported in check 1'
Assert-True (-not ($denyRes.Findings | Where-Object { $_.Check -in '3', '6', '7', '9' })) 'restricted: no findings from checks that were not assessed'
# A principal type of Unknown is a certain orphan even without directory access; the others can't be judged.
Assert-FindingSet $denyRes @('4|(unresolved)|low') 'restricted' -Checks 4
Assert-True ($denyRes.Md.Contains('| **low** | (unresolved) |')) 'restricted: partial check 4 rows shown in the report'

# ============================================================== 5. subscription scope
Write-Host '[5] subscription scope'
$subRes = Invoke-Scenario -Name 'subs' -Responses (New-BaseResponses) -RunArgs @('-Scope', "subs:$S1", '-Checks', '1,5')
Assert-Clean $subRes 'subs'
Assert-FindingSet $subRes @('1|Alice Admin|high', '1|Eve Guest|high', '1|deploy-pipeline|high', '1|(deleted principal)|high', '1|Platform Ops|critical', '1|Global Admin|critical', '1|Break Glass|critical', '5|deploy-pipeline|critical', '5|func-orders|high') 'subs' -Checks 1, 5
Assert-Equal 'inherited' ($subRes.Findings | Where-Object { $_.Principal -eq 'Platform Ops' }).AssignmentType 'subs: management-group assignment shown as inherited'
Assert-True ($subRes.Status[2] -eq 'skipped (not requested)') 'subs: unrequested checks skipped'
$other = Invoke-Scenario -Name 'subs-other-tenant' -Responses (New-BaseResponses) -RunArgs @('-Scope', "subs:$S2")
# The error text wraps at the console width (differently per OS) with a '|' gutter on continuation lines,
# so compare without whitespace, gutters or colour codes.
$flat = $other.Log -replace '\x1b\[[0-9;]*m', '' -replace '[\s|]+', ''
Assert-True ($other.Exit -ne 0 -and $flat.Contains("isintenant$OtherT")) "subs: a subscription in another tenant is refused (log: $($other.Log))"

# ============================================================== summary
if (-not $KeepOutput) { Remove-Item -LiteralPath $Work -Recurse -Force } else { Write-Host "Output kept in $Work" }
Write-Host ''
if ($script:Failures.Count) {
    Write-Host "rbac-auditor tests: $($script:Failures.Count) failed, $script:Passed passed" -ForegroundColor Red
    exit 1
}
Write-Host "rbac-auditor tests: all $script:Passed passed" -ForegroundColor Green
# Explicit: under `pwsh -Command` (GitHub's pwsh shell) the exit code is otherwise the last child process's,
# which is the deliberately refused other-tenant run.
exit 0

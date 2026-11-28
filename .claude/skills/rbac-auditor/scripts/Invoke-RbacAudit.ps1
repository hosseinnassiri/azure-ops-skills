#Requires -Version 7.0
<#
.SYNOPSIS
  Read-only Azure RBAC audit. Writes a markdown report and a CSV to ./reports/rbac-auditor/.

.PARAMETER Scope
  'tenant' (tenant root management group, default), 'mg:<managementGroupId>',
  or 'subs:<subId>[,<subId>...]'. All targets must be in the signed-in tenant.

.PARAMETER Checks
  Subset of checks to run, e.g. 1,5,7. Default: all (1-9).

.PARAMETER ShowOtherTenants
  List subscriptions the login can see in other tenants as "not covered" in the report. Off by default:
  the audit covers the signed-in tenant only, and the others are left out.

.EXAMPLE
  pwsh -NoProfile -File .claude/skills/rbac-auditor/scripts/Invoke-RbacAudit.ps1 -Scope tenant
#>
[CmdletBinding()]
param(
    [string]$Scope = 'tenant',
    [string[]]$ExclusionsPath,
    [string]$OutDir = (Join-Path (Get-Location) (Join-Path 'reports' 'rbac-auditor')),
    [int]$ExpiryDays = 30,
    [int]$StaleDays = 90,
    [string[]]$Checks = @('1', '2', '3', '4', '5', '6', '7', '8', '9'),
    [switch]$ShowOtherTenants,
    # Tests only: answer every az call from <dir>/responses.json and take "now" from <dir>/clock.json.
    [string]$FixtureDir
)

$ErrorActionPreference = 'Stop'
# `pwsh -File` passes "1,5,9" as one string; accept both forms.
$Checks = @($Checks -join ',' -split '[,\s]+' | Where-Object { $_ } | ForEach-Object { [int]$_ })
if ($Checks | Where-Object { $_ -lt 1 -or $_ -gt 9 }) { throw "-Checks must be numbers 1-9." }
$ExclusionsPath = @($ExclusionsPath | Where-Object { $_ } | ForEach-Object { $_ -split ',' })
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot 'AzReadOnly.ps1')

$SkillRoot = Split-Path $PSScriptRoot
$QueryDir = Join-Path $SkillRoot 'queries'
$Now = [DateTimeOffset]::UtcNow
if ($FixtureDir) {
    # Fixture data has absolute dates, so judge it against the fixture's clock, not the system clock.
    Use-AzFixture -Dir $FixtureDir
    $clock = Join-Path $FixtureDir 'clock.json'
    if (Test-Path -LiteralPath $clock) {
        $Now = ConvertTo-UtcOffset (Get-Content -LiteralPath $clock -Raw | ConvertFrom-Json).now
    }
}
$Today = $Now.UtcDateTime.Date

# ============================================================== constants
$PrivRoles = @{
    '8e3af657-a8ff-443c-a75c-2fe8c4bcb635' = 'Owner'
    'b24988ac-6180-42a0-ab88-20f7382dd24c' = 'Contributor'
    '18d7d88d-d35e-4fb5-a5c3-7773c20a72d9' = 'User Access Administrator'
    'f58310d9-a9f6-439a-9e8d-f62e7b41a168' = 'Role Based Access Control Administrator'
}
$RoleGranting = @('8e3af657-a8ff-443c-a75c-2fe8c4bcb635', '18d7d88d-d35e-4fb5-a5c3-7773c20a72d9', 'f58310d9-a9f6-439a-9e8d-f62e7b41a168')
$OwnerUaa = @('8e3af657-a8ff-443c-a75c-2fe8c4bcb635', '18d7d88d-d35e-4fb5-a5c3-7773c20a72d9')
# NB: plain hashtables keyed by int. An [ordered] dictionary indexed by int is positional in PowerShell.
$CheckIds = 1..9
$CheckNames = @{
    1 = 'Privileged roles at management group / subscription scope'
    2 = 'Direct user assignments (not group-based)'
    3 = 'Guest (external) users with role assignments'
    4 = 'Orphaned assignments (principal deleted)'
    5 = 'Service principals / managed identities with Owner or UAA'
    6 = 'Custom roles with wildcard actions'
    7 = "App registration secrets/certificates expired or expiring within $ExpiryDays days"
    8 = 'Permanent (non-PIM) privileged assignments'
    9 = "Principals with no sign-in in $StaleDays+ days"
}
$RiskOrder = @{ critical = 0; high = 1; medium = 2; low = 3 }

$Findings = [System.Collections.Generic.List[object]]::new()
$CheckStatus = @{}
$Warnings = [System.Collections.Generic.List[string]]::new()
foreach ($c in $CheckIds) { $CheckStatus[$c] = if ($c -in $Checks) { 'pending' } else { 'skipped (not requested)' } }

function Add-Finding {
    param([int]$Check, [string]$Risk, $Principal, [string]$Role, [string]$Scope, [string]$AssignmentType,
        [string]$Reason, [string]$Remediation, [string]$AssignmentId = '', [string]$AppId = '')
    $Findings.Add([pscustomobject][ordered]@{
            Check          = $Check
            CheckName      = $CheckNames[$Check]
            Risk           = $Risk
            Principal      = $Principal.DisplayName
            PrincipalType  = $Principal.Type
            ObjectId       = $Principal.Id
            Role           = $Role
            Scope          = $Scope
            AssignmentType = $AssignmentType
            Reason         = $Reason
            Remediation    = $Remediation
            AssignmentId   = $AssignmentId
            AppId          = if ($AppId) { $AppId } else { $Principal.AppId }
            Excluded       = $false
            ExclusionNote  = ''
        })
}

function Get-ScopeLevel([string]$s) {
    if ($s -eq '/') { return 'Root' }
    if ($s -match '(?i)^/providers/microsoft\.management/managementgroups/[^/]+$') { return 'ManagementGroup' }
    if ($s -match '(?i)^/subscriptions/[^/]+$') { return 'Subscription' }
    if ($s -match '(?i)^/subscriptions/[^/]+/resourcegroups/[^/]+$') { return 'ResourceGroup' }
    return 'Resource'
}

# ============================================================== context
Write-Host '[rbac-auditor] Reading context (read-only)...'
$acct = Invoke-AzJson -AzArgs @('account', 'show')
$TenantId = $acct.tenantId
$RunBy = $acct.user.name
$TenantName = $TenantId
try { $org = Invoke-GraphGet -Uri '/v1.0/organization?$select=id,displayName' -All; if ($org) { $TenantName = $org[0].displayName } } catch { }

$allSubs = @(Invoke-AzJson -AzArgs @('account', 'list', '--all'))
$OtherTenantSubs = @($allSubs | Where-Object { $_.tenantId -ne $TenantId })

$ScopeKind = ''; $ScopeArgs = @(); $ScopeMg = ''; $ScopeSubIds = @()
switch -Regex ($Scope) {
    '^tenant$' { $ScopeKind = 'tenant'; $ScopeMg = $TenantId }
    '^mg:(.+)$' { $ScopeKind = 'mg'; $ScopeMg = $Matches[1] }
    '^subs:(.+)$' {
        $ScopeKind = 'subs'
        $ScopeSubIds = @($Matches[1] -split '[,\s]+' | Where-Object { $_ } | ForEach-Object { $_.ToLowerInvariant() })
        foreach ($sid in $ScopeSubIds) {
            $s = $allSubs | Where-Object { $_.id -eq $sid }
            if (-not $s) { throw "Subscription $sid is not visible to $RunBy." }
            if ($s.tenantId -ne $TenantId) { throw "Subscription $sid is in tenant $($s.tenantId), not the signed-in tenant $TenantId. Ask the user to run: az login --tenant $($s.tenantId)" }
        }
    }
    default { throw "Invalid -Scope '$Scope'. Use tenant, mg:<id>, or subs:<id,id>." }
}
$ScopeArgs = if ($ScopeKind -eq 'subs') { @('--subscriptions') + $ScopeSubIds } else { @('--management-groups', $ScopeMg) }

# Management groups and subscriptions inside the scope
$MgPaths = @()
$SubNames = @{}
$containers = Invoke-ArgQuery -ScopeArgs $ScopeArgs -Query "resourcecontainers | where type =~ 'microsoft.resources/subscriptions' or type =~ 'microsoft.management/managementgroups' | project type, name, subscriptionId, displayName = tostring(properties.displayName), subName = name, chain = tostring(properties.details.managementGroupAncestorsChain)"
foreach ($c in $containers) {
    if ($c.type -match 'subscriptions') { $SubNames[$c.subscriptionId.ToLowerInvariant()] = $c.subName }
}
if ($ScopeKind -ne 'subs') {
    try {
        $mgs = Invoke-ArgQuery -ScopeArgs @('--management-groups', $ScopeMg) -Query "resourcecontainers | where type =~ 'microsoft.management/managementgroups' | project name, chain = tostring(properties.details.managementGroupAncestorsChain)"
        $MgPaths = @($mgs | Where-Object { $_.name -eq $ScopeMg -or $_.chain -match [regex]::Escape("`"name`":`"$ScopeMg`"") } |
                ForEach-Object { "/providers/Microsoft.Management/managementGroups/$($_.name)" })
    } catch { }
    if (-not $MgPaths) { $MgPaths = @("/providers/Microsoft.Management/managementGroups/$ScopeMg") }
    $ScopeSubIds = @($SubNames.Keys)
}
foreach ($s in $allSubs) { if (-not $SubNames.ContainsKey($s.id)) { $SubNames[$s.id] = $s.name } }

function Format-Scope([string]$s) {
    if ($s -match '(?i)^/subscriptions/([0-9a-f-]{36})') {
        $n = $SubNames[$Matches[1].ToLowerInvariant()]
        if ($n) { return "$s ($n)" }
    }
    if ($s -eq '/') { return '/ (tenant root)' }
    return $s
}

# ============================================================== role names
$RoleNames = @{}
foreach ($k in $PrivRoles.Keys) { $RoleNames[$k] = $PrivRoles[$k] }
try {
    $defScope = if ($ScopeSubIds) { "/subscriptions/$($ScopeSubIds[0])" } else { $MgPaths[0] }
    $defs = Invoke-AzJson -AzArgs @('role', 'definition', 'list', '--scope', $defScope, '--query', '[].{id:name, n:roleName}')
    foreach ($d in @($defs)) { $RoleNames[$d.id.ToLowerInvariant()] = $d.n }
} catch { $Warnings.Add("Built-in role names could not be listed ($($_.Exception.Message)); role GUIDs shown instead.") }
try {
    $customDefs = Invoke-ArgQuery -ScopeArgs $ScopeArgs -Query "authorizationresources | where type =~ 'microsoft.authorization/roledefinitions' | project roleGuid = tolower(name), roleName = tostring(properties.roleName)"
    foreach ($d in $customDefs) { $RoleNames[$d.roleGuid] = $d.roleName }
} catch { }
function Get-RoleName([string]$guid) { if ($RoleNames.ContainsKey($guid)) { $RoleNames[$guid] } else { $guid } }

# ============================================================== assignment data
# Resource Graph per check, plus root / MG / inherited assignments from ARM
# (Resource Graph does not return assignments at '/' and above-subscription scopes reliably).
$ArgRows = @{}
$argFailed = @{}
foreach ($pair in @(@(1, '01-privileged-scope.kql'), @(2, '02-direct-user.kql'), @(3, '03-guest-candidates.kql'), @(4, '04-orphan-candidates.kql'), @(5, '05-sp-mi-privileged.kql'))) {
    $n = $pair[0]
    $needed = ($n -in $Checks) -or ($n -in 1, 5 -and 8 -in $Checks) -or ($n -eq 4 -and ($Checks | Where-Object { $_ -in 6, 9 }))
    if (-not $needed) { continue }
    try { $ArgRows[$n] = Invoke-ArgQuery -ScopeArgs $ScopeArgs -Query (Read-KqlFile (Join-Path $QueryDir $pair[1])) }
    catch {
        $why = Get-NotAssessedReason -Exception $_.Exception -Permission 'Reader on the audited scope (Resource Graph)'
        $argFailed[$n] = if ($why) { "not assessed ($why)" } else { "error ($($_.Exception.Message))" }
        $ArgRows[$n] = @()
    }
}

$Supplement = [System.Collections.Generic.List[object]]::new()
function Add-ArmAssignments([string]$ListScope, [switch]$Inherited, [scriptblock]$Keep) {
    $a = @('role', 'assignment', 'list', '--scope', $ListScope, '--fill-principal-name', 'false')
    if ($Inherited) { $a += '--include-inherited' }
    try { $rows = @(Invoke-AzJson -AzArgs $a) }
    catch { $Warnings.Add("Could not list assignments at scope '$ListScope': $($_.Exception.Data['Detail'])"); return }
    foreach ($r in $rows) {
        if (-not (& $Keep $r)) { continue }
        $guid = ($r.roleDefinitionId -split '/')[-1].ToLowerInvariant()
        if ($r.roleDefinitionName -and -not $RoleNames.ContainsKey($guid)) { $RoleNames[$guid] = $r.roleDefinitionName }
        $Supplement.Add([pscustomobject]@{
                assignmentId = $r.id.ToLowerInvariant(); principalId = $r.principalId; principalType = $r.principalType
                roleGuid = $guid; roleName = ''; scope = $r.scope; scopeLevel = (Get-ScopeLevel $r.scope)
                subscriptionId = ''; createdOn = [string]$r.createdOn; inherited = [bool]$Inherited
                unknownType = ($r.principalType -eq 'Unknown' -or -not $r.principalType)
            })
    }
}
$mgLower = @($MgPaths | ForEach-Object { $_.ToLowerInvariant() })
switch ($ScopeKind) {
    'tenant' {
        Add-ArmAssignments -ListScope '/' -Keep { param($r) $r.scope -eq '/' }
        foreach ($mg in $MgPaths) { Add-ArmAssignments -ListScope $mg -Keep { param($r) $r.scope.ToLowerInvariant() -eq $mg.ToLowerInvariant() } }
    }
    'mg' {
        foreach ($mg in $MgPaths) { Add-ArmAssignments -ListScope $mg -Keep { param($r) $r.scope.ToLowerInvariant() -eq $mg.ToLowerInvariant() } }
        Add-ArmAssignments -ListScope $MgPaths[0] -Inherited -Keep { param($r) $r.scope.ToLowerInvariant() -notin $mgLower -and $r.scope -notmatch '(?i)^/subscriptions/' }
    }
    'subs' {
        foreach ($sid in $ScopeSubIds) { Add-ArmAssignments -ListScope "/subscriptions/$sid" -Inherited -Keep { param($r) $r.scope -notmatch '(?i)^/subscriptions/' } }
    }
}
# de-duplicate supplement against itself (subs share inherited rows)
$Supplement = @($Supplement | Group-Object assignmentId | ForEach-Object { $_.Group[0] })

$CheckFilter = @{
    1 = { param($r) $PrivRoles.ContainsKey($r.roleGuid) -and $r.scopeLevel -in 'Root', 'ManagementGroup', 'Subscription' }
    2 = { param($r) $r.principalType -eq 'User' }
    3 = { param($r) $r.principalType -in 'User', 'ForeignGroup' }
    4 = { param($r) $true }
    5 = { param($r) $r.principalType -eq 'ServicePrincipal' -and $r.roleGuid -in $OwnerUaa }
}
function Get-CheckRows([int]$n) {
    $seen = @{}; $out = [System.Collections.Generic.List[object]]::new()
    foreach ($r in @($ArgRows[$n])) {
        if ($null -eq $r) { continue }
        $r | Add-Member -NotePropertyName inherited -NotePropertyValue $false -Force
        $seen[$r.assignmentId] = $true; $out.Add($r)
    }
    foreach ($r in $Supplement) { if (-not $seen[$r.assignmentId] -and (& $CheckFilter[$n] $r)) { $seen[$r.assignmentId] = $true; $out.Add($r) } }
    # Unrolled on purpose: callers wrap in @(). (`return , $arr` + `@()` nests the array.)
    return $out.ToArray()
}
function Get-AssignmentType($r) {
    if ($r.inherited) { return 'inherited' }
    if ($r.principalType -in 'Group', 'ForeignGroup') { return 'group' }
    return 'direct'
}

# ============================================================== principals
$PrincipalCache = @{}
$script:DirectoryDenied = $null
function Resolve-Principal([string]$id, [string]$argType) {
    if ($PrincipalCache.ContainsKey($id)) { return $PrincipalCache[$id] }
    $p = [pscustomobject]@{ Id = $id; DisplayName = ''; Type = $argType; Upn = ''; AppId = ''; Deleted = $false; Resolved = $false; Raw = $null }
    if ($script:DirectoryDenied) { $p.DisplayName = '(unresolved)'; $PrincipalCache[$id] = $p; return $p }
    try {
        $o = Invoke-GraphGet -Uri "/v1.0/directoryObjects/$id`?`$select=id,displayName,userPrincipalName,userType,servicePrincipalType,appId,mail"
        $p.Resolved = $true; $p.DisplayName = $o.displayName; $p.Raw = $o
        switch ($o.'@odata.type') {
            '#microsoft.graph.user' {
                $p.Upn = $o.userPrincipalName
                $p.Type = if ($o.userType -eq 'Guest' -or $o.userPrincipalName -match '#EXT#') { 'Guest' } else { 'User' }
            }
            '#microsoft.graph.group' { $p.Type = 'Group' }
            '#microsoft.graph.servicePrincipal' {
                $p.AppId = $o.appId
                $p.Type = if ($o.servicePrincipalType -eq 'ManagedIdentity') { 'ManagedIdentity' } else { 'ServicePrincipal' }
            }
            default { $p.Type = ($o.'@odata.type' -replace '#microsoft.graph.', '') }
        }
    } catch {
        $code = [string]$_.Exception.Data['Code']
        if ($code -eq 'Request_ResourceNotFound') { $p.Deleted = $true; $p.Resolved = $true; $p.DisplayName = '(deleted principal)'; $p.Type = 'Unknown' }
        else {
            $why = Get-NotAssessedReason -Exception $_.Exception -Permission 'Directory.Read.All'
            if ($why) { $script:DirectoryDenied = $why }
            $p.DisplayName = '(unresolved)'
        }
    }
    $PrincipalCache[$id] = $p
    return $p
}
$GroupSizeCache = @{}
function Get-GroupSize([string]$id) {
    if ($GroupSizeCache.ContainsKey($id)) { return $GroupSizeCache[$id] }
    $n = $null
    try { $members = Invoke-GraphGet -Uri "/v1.0/groups/$id/transitiveMembers?`$select=id&`$top=999" -All; $n = $members.Count } catch { }
    $GroupSizeCache[$id] = $n
    return $n
}

function Get-PrivReason([string]$roleGuid) {
    switch ($roleGuid) {
        '8e3af657-a8ff-443c-a75c-2fe8c4bcb635' { 'full control including granting access to others' }
        '18d7d88d-d35e-4fb5-a5c3-7773c20a72d9' { 'can grant any role, including Owner (privilege escalation path)' }
        'f58310d9-a9f6-439a-9e8d-f62e7b41a168' { 'can create and delete role assignments (privilege escalation path)' }
        'b24988ac-6180-42a0-ab88-20f7382dd24c' { 'can create, change and delete every resource (but not grant access)' }
        default { 'privileged role' }
    }
}

function Set-Status([int]$n, [string]$status) { $CheckStatus[$n] = $status }

# ============================================================== check 1
if (1 -in $Checks) {
    if ($argFailed[1]) { Set-Status 1 $argFailed[1] } else {
        foreach ($r in (Get-CheckRows 1)) {
            $p = Resolve-Principal $r.principalId $r.principalType
            $role = Get-RoleName $r.roleGuid
            $grants = $r.roleGuid -in $RoleGranting
            $atype = Get-AssignmentType $r
            $risk = if ($r.scopeLevel -in 'Root', 'ManagementGroup') { if ($grants) { 'critical' } else { 'high' } } else { 'high' }
            $below = switch ($r.scopeLevel) { 'Root' { 'every management group, subscription and resource in the tenant' } 'ManagementGroup' { 'every subscription and resource under this management group' } default { 'every resource group and resource in this subscription' } }
            $reason = "$role at $($r.scopeLevel.ToLower()) scope: $(Get-PrivReason $r.roleGuid) over $below."
            $rem = "Confirm a current business need. Reduce to the least-privileged role at the narrowest scope; prefer PIM-eligible (just-in-time) assignment through a group."
            if ($p.Type -eq 'Group') {
                $size = Get-GroupSize $p.Id
                if ($null -ne $size) { $reason += " Group has $size transitive member(s), all of whom inherit this." }
                $rem = "Review the group's membership and owners (whoever can change membership effectively holds $role). Make membership PIM-eligible or time-bound."
            }
            if ($r.scope -eq '/' -and $r.roleGuid -eq '18d7d88d-d35e-4fb5-a5c3-7773c20a72d9' -and $p.Type -in 'User', 'Guest') {
                $reason = "User Access Administrator at the tenant root '/': this is what Entra ID 'Elevate access' (Access management for Azure resources) grants a Global Administrator. It allows granting any role on every subscription and management group."
                $rem = "If elevation is no longer needed, have the user turn it off: Entra ID > Properties > 'Access management for Azure resources' = No (this removes the root assignment). Elevate only for the task at hand."
            }
            Add-Finding -Check 1 -Risk $risk -Principal $p -Role $role -Scope (Format-Scope $r.scope) -AssignmentType $atype -Reason $reason -Remediation $rem -AssignmentId $r.assignmentId
        }
        Set-Status 1 'ran'
    }
}

# ============================================================== check 2
if (2 -in $Checks) {
    if ($argFailed[2]) { Set-Status 2 $argFailed[2] } else {
        foreach ($r in (Get-CheckRows 2)) {
            $p = Resolve-Principal $r.principalId $r.principalType
            if ($p.Deleted) { continue }  # reported by check 4
            $role = Get-RoleName $r.roleGuid
            $priv = $PrivRoles.ContainsKey($r.roleGuid)
            $risk = if ($priv) { 'medium' } else { 'low' }
            $reason = if ($priv) { "Privileged role '$role' assigned directly to a $($p.Type.ToLower()), not through a group; harder to review and to remove when the person changes role." }
            else { "Role '$role' assigned directly to a $($p.Type.ToLower()) rather than through a group." }
            $rem = "Assign '$role' to an Entra security group representing the job function (PIM-eligible if privileged), add the user to it, then remove the direct assignment."
            Add-Finding -Check 2 -Risk $risk -Principal $p -Role $role -Scope (Format-Scope $r.scope) -AssignmentType (Get-AssignmentType $r) -Reason $reason -Remediation $rem -AssignmentId $r.assignmentId
        }
        Set-Status 2 'ran'
    }
}

# ============================================================== check 3
if (3 -in $Checks) {
    if ($argFailed[3]) { Set-Status 3 $argFailed[3] } else {
        $rows = Get-CheckRows 3
        foreach ($r in $rows) {
            $p = Resolve-Principal $r.principalId $r.principalType
            if (-not ($p.Type -eq 'Guest' -or $r.principalType -eq 'ForeignGroup')) { continue }
            $role = Get-RoleName $r.roleGuid
            $risk = if ($r.roleGuid -in $RoleGranting) { 'critical' } elseif ($PrivRoles.ContainsKey($r.roleGuid)) { 'high' } else { 'medium' }
            $who = if ($r.principalType -eq 'ForeignGroup') { 'a foreign (external tenant) group' } else { 'an external guest user' }
            $reason = "'$role' is held by $who; access is governed by another organisation's identity lifecycle."
            $rem = "Confirm the guest still needs access and has an internal sponsor. Prefer time-bound access (Entra ID Governance access package or PIM-eligible) or remove the assignment."
            Add-Finding -Check 3 -Risk $risk -Principal $p -Role $role -Scope (Format-Scope $r.scope) -AssignmentType (Get-AssignmentType $r) -Reason $reason -Remediation $rem -AssignmentId $r.assignmentId
        }
        if ($script:DirectoryDenied) { Set-Status 3 "not assessed ($($script:DirectoryDenied))" } else { Set-Status 3 'ran' }
    }
}

# ============================================================== check 4
if (4 -in $Checks) {
    if ($argFailed[4]) { Set-Status 4 $argFailed[4] } else {
        foreach ($r in (Get-CheckRows 4)) {
            $p = Resolve-Principal $r.principalId $r.principalType
            if (-not ($r.unknownType -or $p.Deleted)) { continue }
            $role = Get-RoleName $r.roleGuid
            $priv = $PrivRoles.ContainsKey($r.roleGuid)
            $risk = if ($priv) { 'high' } else { 'low' }
            $reason = "Assignment of '$role' points to a principal that no longer exists in the directory (originally $($r.principalType)). It clutters reviews and hides the real access picture."
            $rem = "Remove the orphaned assignment: Access control (IAM) > Role assignments > filter type 'Unknown' / 'Identity not found' at this scope."
            Add-Finding -Check 4 -Risk $risk -Principal $p -Role $role -Scope (Format-Scope $r.scope) -AssignmentType (Get-AssignmentType $r) -Reason $reason -Remediation $rem -AssignmentId $r.assignmentId
        }
        # Without directory access, only assignments Resource Graph types 'Unknown' are known orphans.
        if ($script:DirectoryDenied) { Set-Status 4 "partial (only assignments with principal type Unknown; the rest not assessed ($($script:DirectoryDenied)))" } else { Set-Status 4 'ran' }
    }
}

# ============================================================== check 5
if (5 -in $Checks) {
    if ($argFailed[5]) { Set-Status 5 $argFailed[5] } else {
        foreach ($r in (Get-CheckRows 5)) {
            $p = Resolve-Principal $r.principalId $r.principalType
            if ($p.Deleted) { continue }
            $role = Get-RoleName $r.roleGuid
            $risk = if ($r.scopeLevel -in 'Root', 'ManagementGroup', 'Subscription') { 'critical' } else { 'high' }
            $kind = if ($p.Type -eq 'ManagedIdentity') { 'managed identity' } else { 'service principal' }
            $holder = if ($p.Type -eq 'ManagedIdentity') { 'anyone who can run code on the resource the identity is attached to' } else { "anyone holding this app's credentials or owning the app registration" }
            $reason = "A $kind holds '$role' ($(Get-PrivReason $r.roleGuid)) at $($r.scopeLevel.ToLower()) scope, so $holder effectively holds it too."
            $rem = "Replace '$role' with the narrowest role the workload actually needs (e.g. Contributor or a resource-specific role on the resource group). If it must assign roles, use Role Based Access Control Administrator with a condition limiting which roles it can assign."
            Add-Finding -Check 5 -Risk $risk -Principal $p -Role $role -Scope (Format-Scope $r.scope) -AssignmentType (Get-AssignmentType $r) -Reason $reason -Remediation $rem -AssignmentId $r.assignmentId
        }
        Set-Status 5 'ran'
    }
}

# ============================================================== check 6
if (6 -in $Checks) {
    try {
        $roles = Invoke-ArgQuery -ScopeArgs $ScopeArgs -Query (Read-KqlFile (Join-Path $QueryDir '06-wildcard-custom-roles.kql'))
        $allAssign = @(Get-CheckRows 4)
        foreach ($cr in $roles) {
            $acts = @($cr.wildcardActions)
            $risk = if ($acts -contains '*') { 'critical' }
            elseif ($acts | Where-Object { $_ -match '(?i)^microsoft\.authorization/\*|^\*/' }) { 'high' }
            else { 'medium' }
            $uses = @($allAssign | Where-Object { $_.roleGuid -eq $cr.roleGuid }).Count
            $p = [pscustomobject]@{ Id = $cr.roleGuid; DisplayName = $cr.roleName; Type = 'CustomRole'; AppId = '' }
            $reason = "Custom role grants wildcard action(s): $($acts -join ', '). Assigned $uses time(s) in scope. Wildcards silently pick up new operations as providers add them."
            $rem = 'Replace wildcards with the explicit operations the role needs; move Microsoft.Authorization/* into NotActions unless the role is meant to manage access.'
            Add-Finding -Check 6 -Risk $risk -Principal $p -Role $cr.roleName -Scope ([string]$cr.assignableScopes) -AssignmentType 'n/a (role definition)' -Reason $reason -Remediation $rem
        }
        Set-Status 6 'ran'
    } catch {
        $why = Get-NotAssessedReason -Exception $_.Exception -Permission 'Reader on the audited scope (Resource Graph)'
        Set-Status 6 $(if ($why) { "not assessed ($why)" } else { "error ($($_.Exception.Message))" })
    }
}

# ============================================================== check 7
if (7 -in $Checks) {
    try {
        $apps = Invoke-GraphGet -Uri '/v1.0/applications?$select=id,appId,displayName,passwordCredentials,keyCredentials&$top=999' -All
        foreach ($app in $apps) {
            $p = [pscustomobject]@{ Id = $app.id; DisplayName = $app.displayName; Type = 'AppRegistration'; AppId = $app.appId }
            $creds = @(@($app.passwordCredentials) | Where-Object { $_ } | ForEach-Object { [pscustomobject]@{ Kind = 'client secret'; C = $_ } }) +
            @(@($app.keyCredentials) | Where-Object { $_ } | ForEach-Object { [pscustomobject]@{ Kind = 'certificate'; C = $_ } })
            foreach ($x in $creds) {
                if (-not $x.C.endDateTime) { continue }
                $end = ConvertTo-UtcOffset $x.C.endDateTime
                $days = [math]::Floor(($end - $Now).TotalDays)
                if ($days -gt $ExpiryDays) { continue }
                $label = if ($x.C.displayName) { "$($x.Kind) '$($x.C.displayName)'" } else { "$($x.Kind) (unnamed)" }
                $endStr = $end.UtcDateTime.ToString('yyyy-MM-dd')
                if ($end -lt $Now) {
                    # Low: an expired credential can't be used to sign in. It's hygiene, not an access risk, and
                    # rating it critical buried the real access findings.
                    $risk = 'low'
                    $reason = "$label (keyId $($x.C.keyId)) expired on $endStr ($(-$days) days ago). It can no longer be used to sign in, but anything still configured with it is failing, and stale credentials obscure which secrets are live."
                    $rem = 'Confirm nothing depends on it, then remove the expired credential. Move the app to certificates, managed identity or workload identity federation where possible.'
                } else {
                    $risk = if ($days -le 7) { 'high' } else { 'medium' }
                    $reason = "$label (keyId $($x.C.keyId)) expires on $endStr (in $days days)."
                    $rem = "Rotate before $($endStr): add a new credential, update every consumer (e.g. Key Vault reference), verify, then remove the old one. Prefer certificates or workload identity federation over secrets."
                }
                Add-Finding -Check 7 -Risk $risk -Principal $p -Role $label -Scope "app registration (appId $($app.appId))" -AssignmentType 'n/a (credential)' -Reason $reason -Remediation $rem
            }
        }
        Set-Status 7 "ran ($(@($apps).Count) app registrations scanned)"
    } catch {
        $why = Get-NotAssessedReason -Exception $_.Exception -Permission 'Application.Read.All'
        Set-Status 7 $(if ($why) { "not assessed ($why)" } else { "error ($($_.Exception.Message))" })
    }
}

# ============================================================== licences (for 8 and 9)
$HasP1 = $false; $HasP2 = $false; $SkuReadable = $true
try {
    $skus = Invoke-GraphGet -Uri '/v1.0/subscribedSkus?$select=skuPartNumber,servicePlans,capabilityStatus' -All
    foreach ($s in $skus) {
        if ($s.capabilityStatus -ne 'Enabled') { continue }
        foreach ($sp in @($s.servicePlans)) {
            if ($sp.servicePlanName -eq 'AAD_PREMIUM_P2') { $HasP2 = $true; $HasP1 = $true }
            if ($sp.servicePlanName -eq 'AAD_PREMIUM') { $HasP1 = $true }
        }
    }
} catch { $SkuReadable = $false }

# ============================================================== check 8
if (8 -in $Checks) {
    try {
        $pimTypes = Invoke-ArgQuery -ScopeArgs $ScopeArgs -Query (Read-KqlFile (Join-Path $QueryDir '08-pim-schedules.kql'))
        $instType = $pimTypes | Where-Object { $_.type -match 'roleassignmentscheduleinstances' }
        if (-not $instType) {
            if (-not $HasP2 -and $SkuReadable) {
                Set-Status 8 'not assessed (missing licence: Entra ID P2). Without PIM, every privileged assignment in checks 1 and 5 is permanent'
            } else {
                Set-Status 8 'not assessed (PIM schedule data not visible in Resource Graph; the ARM roleAssignmentScheduleInstances API is outside the allowed read-only command set)'
            }
        } else {
            # PIM data present: an assignment is "PIM-managed" if a schedule instance with an end date or Activated type points at it.
            $inst = Invoke-ArgQuery -ScopeArgs $ScopeArgs -Query "authorizationresources | where type =~ 'microsoft.authorization/roleassignmentscheduleinstances' | project origin = tolower(tostring(properties.originRoleAssignmentId)), assignmentType = tostring(properties.assignmentType), endDateTime = tostring(properties.endDateTime)"
            $managed = @{}
            foreach ($i in $inst) { if ($i.assignmentType -eq 'Activated' -or $i.endDateTime) { $managed[$i.origin] = $true } }
            # Every privileged assignment from checks 1 and 5 (5 adds identities at resource group / resource scope).
            $priv = @((Get-CheckRows 1)) + @((Get-CheckRows 5)) + @($Supplement | Where-Object { $PrivRoles.ContainsKey($_.roleGuid) })
            $priv = @($priv | Group-Object assignmentId | ForEach-Object { $_.Group[0] })
            foreach ($r in $priv) {
                if ($managed[$r.assignmentId]) { continue }
                $p = Resolve-Principal $r.principalId $r.principalType
                if ($p.Deleted) { continue }  # reported by check 4
                $role = Get-RoleName $r.roleGuid
                $risk = if ($r.roleGuid -in $RoleGranting) { 'high' } else { 'medium' }
                Add-Finding -Check 8 -Risk $risk -Principal $p -Role $role -Scope (Format-Scope $r.scope) -AssignmentType (Get-AssignmentType $r) `
                    -Reason "Permanent active '$role' assignment with no PIM schedule (standing access)." `
                    -Remediation 'Convert to a PIM-eligible assignment with approval/MFA on activation and a maximum activation duration; keep at most two documented break-glass accounts permanent.' -AssignmentId $r.assignmentId
            }
            Set-Status 8 'ran (PIM branch tested on synthetic data only; verify results against PIM in the portal)'
        }
    } catch {
        $why = Get-NotAssessedReason -Exception $_.Exception -Permission 'Reader on the audited scope (Resource Graph)'
        Set-Status 8 $(if ($why) { "not assessed ($why)" } else { "error ($($_.Exception.Message))" })
    }
}

# ============================================================== check 9
if (9 -in $Checks) {
    $threshold = $Now.AddDays(-$StaleDays)
    $assign = @(Get-CheckRows 4)
    $byPrincipal = $assign | Group-Object principalId
    $parts = @()

    # ---- users
    $userMode = 'ok'
    try { $null = Invoke-GraphGet -Uri '/v1.0/users?$select=id,signInActivity&$top=1' }
    catch {
        $why = Get-NotAssessedReason -Exception $_.Exception -Permission 'AuditLog.Read.All'
        $userMode = if ($why) { $why } else { "error: $($_.Exception.Data['Code'])" }
    }
    # ---- service principals
    $spMode = 'ok'; $spActivity = @{}
    try {
        $acts = Invoke-GraphGet -Uri '/beta/reports/servicePrincipalSignInActivities' -All
        foreach ($a in $acts) { $spActivity[$a.appId] = $a }
    } catch {
        $why = Get-NotAssessedReason -Exception $_.Exception -Permission 'AuditLog.Read.All'
        $spMode = if ($why) { $why } else { "error: $($_.Exception.Data['Code'])" }
    }

    foreach ($g in $byPrincipal) {
        $first = $g.Group[0]
        $p = Resolve-Principal $first.principalId $first.principalType
        if ($p.Deleted -or $p.Type -in 'Group', 'Unknown') { continue }
        $roles = @($g.Group | ForEach-Object { Get-RoleName $_.roleGuid } | Sort-Object -Unique)
        $scopes = @($g.Group | ForEach-Object { Format-Scope $_.scope } | Sort-Object -Unique)
        $isPriv = [bool]($g.Group | Where-Object { $PrivRoles.ContainsKey($_.roleGuid) })
        $last = $null; $known = $false
        if ($p.Type -in 'User', 'Guest') {
            if ($userMode -ne 'ok') { continue }
            try {
                $u = Invoke-GraphGet -Uri "/v1.0/users/$($p.Id)?`$select=id,signInActivity"
                $known = $true
                $cands = @($u.signInActivity.lastSignInDateTime, $u.signInActivity.lastNonInteractiveSignInDateTime, $u.signInActivity.lastSuccessfulSignInDateTime) | Where-Object { $_ }
                if ($cands) { $last = @($cands | ForEach-Object { ConvertTo-UtcOffset $_ } | Sort-Object -Descending)[0] }
            } catch { continue }
        } elseif ($p.Type -in 'ServicePrincipal', 'ManagedIdentity') {
            if ($spMode -ne 'ok' -or -not $p.AppId) { continue }
            $known = $true
            $rec = $spActivity[$p.AppId]
            if ($rec -and $rec.lastSignInActivity -and $rec.lastSignInActivity.lastSignInDateTime) {
                $last = ConvertTo-UtcOffset $rec.lastSignInActivity.lastSignInDateTime
            }
        }
        if (-not $known) { continue }
        if ($last -and $last -ge $threshold) { continue }
        if ($last) {
            $days = [math]::Floor(($Now - $last).TotalDays)
            $risk = if ($isPriv) { 'high' } else { 'medium' }
            $reason = "Last sign-in $($last.UtcDateTime.ToString('yyyy-MM-dd')) ($days days ago) but still holds $($roles.Count) role(s)$(if ($isPriv) { ' including a privileged role' })."
        } else {
            $risk = if ($isPriv) { 'medium' } else { 'low' }
            $reason = "No sign-in recorded in the sign-in activity retention window, but holds $($roles.Count) role(s)$(if ($isPriv) { ' including a privileged role' })."
        }
        $rem = if ($p.Type -in 'User', 'Guest') { 'Confirm with the manager/sponsor whether access is still needed; remove the role assignments (and disable the account if it is unused).' }
        else { 'Confirm the workload is still deployed. If not, remove its role assignments and delete the app registration / identity; if it is, reduce roles to what it uses.' }
        Add-Finding -Check 9 -Risk $risk -Principal $p -Role ($roles -join '; ') -Scope ($scopes -join '; ') -AssignmentType 'n/a (principal)' -Reason $reason -Remediation $rem
    }
    $parts += if ($userMode -eq 'ok') { 'users: assessed' } else { "users: not assessed ($userMode)" }
    $parts += if ($spMode -eq 'ok') { 'service principals/managed identities: assessed' } else { "service principals: not assessed ($spMode)" }
    $status = if ($userMode -eq 'ok' -and $spMode -eq 'ok') { 'ran' } elseif ($userMode -ne 'ok' -and $spMode -ne 'ok') { "not assessed ($($parts -join '; '))" } else { "partial ($($parts -join '; '))" }
    Set-Status 9 $status
}

# ============================================================== exclusions
function Read-Exclusions([string]$Path) {
    $items = @(); $cur = $null
    foreach ($line in Get-Content -LiteralPath $Path) {
        $l = ($line -replace '\s+#.*$', '').TrimEnd()
        if (-not $l.Trim() -or $l.Trim().StartsWith('#') -or $l -match '^\S.*:\s*$') { continue }
        if ($l -match '^\s*-\s+(\w+):\s*(.*)$') { if ($cur) { $items += [pscustomobject]$cur }; $cur = [ordered]@{}; $cur[$Matches[1]] = $Matches[2].Trim().Trim('"', "'") ; continue }
        if ($l -match '^\s+(\w+):\s*(.*)$' -and $cur) { $cur[$Matches[1]] = $Matches[2].Trim().Trim('"', "'") }
    }
    if ($cur) { $items += [pscustomobject]$cur }
    return $items
}
if (-not $ExclusionsPath) {
    $ExclusionsPath = @((Join-Path $SkillRoot 'exclusions.yaml'), (Join-Path (Get-Location) 'exclusions.local.yaml')) | Where-Object { Test-Path $_ }
}
$Exclusions = @()
foreach ($ep in @($ExclusionsPath)) { if ($ep -and (Test-Path $ep)) { $Exclusions += Read-Exclusions $ep } }
$ExpiredExclusions = @()
foreach ($e in $Exclusions) {
    if (-not $e.principalId) { continue }
    $review = $null
    if ($e.PSObject.Properties['reviewDate'] -and $e.reviewDate) { try { $review = [datetime]::ParseExact($e.reviewDate, 'yyyy-MM-dd', $null) } catch { } }
    if (-not $review) { $ExpiredExclusions += [pscustomobject]@{ E = $e; Why = 'missing or invalid reviewDate (yyyy-MM-dd)' }; continue }
    if ($review -lt $Today) { $ExpiredExclusions += [pscustomobject]@{ E = $e; Why = "review date $($e.reviewDate) has passed" }; continue }
    $checkList = if ($e.PSObject.Properties['checks'] -and $e.checks) { @($e.checks.Trim('[', ']') -split '[,\s]+' | Where-Object { $_ } | ForEach-Object { [int]$_ }) } else { $null }
    foreach ($f in $Findings) {
        if ($f.ObjectId -ne $e.principalId -and $f.AppId -ne $e.principalId) { continue }
        if ($checkList -and $f.Check -notin $checkList) { continue }
        $f.Excluded = $true
        $f.ExclusionNote = "$($e.reason) (review by $($e.reviewDate))"
    }
}

# ============================================================== report
if (-not (Test-Path $OutDir)) { New-Item -ItemType Directory -Path $OutDir | Out-Null }
$stamp = $Now.UtcDateTime.ToString('yyyyMMdd-HHmm')
$base = Join-Path $OutDir "rbac-audit-$($TenantId.Substring(0,8))-$stamp"
$mdPath = "$base.md"; $csvPath = "$base.csv"

$active = @($Findings | Where-Object { -not $_.Excluded } | Sort-Object { $_.Check }, { $RiskOrder[$_.Risk] }, Principal)
$excluded = @($Findings | Where-Object { $_.Excluded })
function Esc([string]$s) { ($s -replace '\|', '\|' -replace "`r?`n", ' ') }

$md = [System.Text.StringBuilder]::new()
$null = $md.AppendLine("# Azure RBAC audit: $TenantName")
$null = $md.AppendLine()
$null = $md.AppendLine("> Contains identity data. Do not commit or share outside the security team.")
$null = $md.AppendLine()
$null = $md.AppendLine("| | |`n|---|---|")
$null = $md.AppendLine("| Generated (UTC) | $($Now.UtcDateTime.ToString('yyyy-MM-dd HH:mm')) |")
$null = $md.AppendLine("| Tenant | $TenantName (``$TenantId``) |")
$null = $md.AppendLine("| Scope | ``$Scope`` |")
$null = $md.AppendLine("| Subscriptions in scope | $((@($ScopeSubIds | ForEach-Object { "$($SubNames[$_]) (``$_``)" }) -join '<br>')) |")
$null = $md.AppendLine("| Run by | $RunBy |")
$null = $md.AppendLine("| Thresholds | credential expiry $ExpiryDays days, stale sign-in $StaleDays days |")
$null = $md.AppendLine("| Mode | read-only; remediation is advisory text only |")
$null = $md.AppendLine()

$null = $md.AppendLine('## Summary by risk')
$null = $md.AppendLine()
$null = $md.AppendLine('| Risk | Findings |')
$null = $md.AppendLine('|---|---:|')
foreach ($rk in 'critical', 'high', 'medium', 'low') { $null = $md.AppendLine("| $rk | $(@($active | Where-Object Risk -eq $rk).Count) |") }
$null = $md.AppendLine("| **total** | **$($active.Count)** |")
$null = $md.AppendLine()
if ($excluded) { $null = $md.AppendLine("$($excluded.Count) finding(s) suppressed by exclusions (listed at the end).`n") }

$null = $md.AppendLine('## Checks')
$null = $md.AppendLine()
$null = $md.AppendLine('| # | Check | Status | Findings |')
$null = $md.AppendLine('|---:|---|---|---:|')
foreach ($c in $CheckIds) { $null = $md.AppendLine("| $c | $($CheckNames[$c]) | $(Esc $CheckStatus[$c]) | $(@($active | Where-Object Check -eq $c).Count) |") }
$null = $md.AppendLine()
if ($ShowOtherTenants -and $OtherTenantSubs) {
    $null = $md.AppendLine("**Not covered (other tenants):** $((@($OtherTenantSubs | ForEach-Object { "$($_.name) (tenant ``$($_.tenantId)``)" }) -join '; ')). Run ``az login --tenant <id>`` and re-run the audit per tenant.")
    $null = $md.AppendLine()
}
if ($Warnings) { $null = $md.AppendLine('**Warnings:**'); foreach ($w in $Warnings) { $null = $md.AppendLine("- $(Esc $w)") }; $null = $md.AppendLine() }

$null = $md.AppendLine('## Findings by check')
foreach ($c in $CheckIds) {
    $null = $md.AppendLine()
    $null = $md.AppendLine("### $c. $($CheckNames[$c])")
    $null = $md.AppendLine()
    $rows = @($active | Where-Object Check -eq $c)
    if ($CheckStatus[$c] -notmatch '^(ran|partial)') { $null = $md.AppendLine("_$(Esc $CheckStatus[$c])_"); continue }
    if (-not $rows) { $null = $md.AppendLine('No findings.'); continue }
    $null = $md.AppendLine('| Risk | Principal | Type | Object ID | Role | Scope | Assignment | Reason | Suggested remediation |')
    $null = $md.AppendLine('|---|---|---|---|---|---|---|---|---|')
    foreach ($f in $rows) {
        $null = $md.AppendLine("| **$($f.Risk)** | $(Esc $f.Principal) | $($f.PrincipalType) | ``$($f.ObjectId)`` | $(Esc $f.Role) | $(Esc $f.Scope) | $($f.AssignmentType) | $(Esc $f.Reason) | $(Esc $f.Remediation) |")
    }
}
$null = $md.AppendLine()
$null = $md.AppendLine('## Exclusions')
$null = $md.AppendLine()
if ($excluded) {
    $null = $md.AppendLine('| Check | Principal | Object ID | Role | Scope | Exclusion |')
    $null = $md.AppendLine('|---:|---|---|---|---|---|')
    foreach ($f in $excluded) { $null = $md.AppendLine("| $($f.Check) | $(Esc $f.Principal) | ``$($f.ObjectId)`` | $(Esc $f.Role) | $(Esc $f.Scope) | $(Esc $f.ExclusionNote) |") }
} else { $null = $md.AppendLine('No findings were suppressed.') }
if ($ExpiredExclusions) {
    $null = $md.AppendLine()
    $null = $md.AppendLine('**Exclusions not applied (needs review):**')
    foreach ($x in $ExpiredExclusions) { $null = $md.AppendLine("- ``$($x.E.principalId)`` $(Esc $x.E.displayName): $($x.Why)") }
}
$null = $md.AppendLine()
$null = $md.AppendLine('---')
$null = $md.AppendLine('Generated by the rbac-auditor skill. Only read operations were used (Resource Graph, `az role ... list`, Microsoft Graph GET). Credential values are never collected, only names, key IDs and dates.')

Set-Content -LiteralPath $mdPath -Value $md.ToString() -Encoding utf8
$Findings | Sort-Object { $_.Check }, { $RiskOrder[$_.Risk] } |
    Select-Object Check, CheckName, Risk, Principal, PrincipalType, ObjectId, Role, Scope, AssignmentType, Reason, Remediation, AssignmentId, Excluded, ExclusionNote |
    Export-Csv -LiteralPath $csvPath -Encoding utf8

# ============================================================== console summary
Write-Host ''
Write-Host "[rbac-auditor] Tenant: $TenantName ($TenantId)  Scope: $Scope"
foreach ($c in $CheckIds) { Write-Host ("  {0}. {1,-60} {2}" -f $c, $CheckNames[$c], $CheckStatus[$c]) }
Write-Host ("  Findings: critical={0} high={1} medium={2} low={3} (excluded={4})" -f `
    @($active | Where-Object Risk -eq 'critical').Count, @($active | Where-Object Risk -eq 'high').Count,
    @($active | Where-Object Risk -eq 'medium').Count, @($active | Where-Object Risk -eq 'low').Count, $excluded.Count)
Write-Host "  Report: $mdPath"
Write-Host "  CSV:    $csvPath"
if ($FixtureDir) { Set-Content -LiteralPath (Join-Path $OutDir 'fixture-unmatched.log') -Value @($script:FixtureUnmatched) -Encoding utf8 }

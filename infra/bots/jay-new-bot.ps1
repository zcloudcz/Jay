# Jay: create, update or remove a bot on this Windows computer with ONE command.
#
#   & ([scriptblock]::Create((irm https://app.jaychat.app/bots/new-bot.ps1))) -Name 'My bot' -Owner CT-XXXX-XXXX -Provider anthropic
#
# Spec: docs/superpowers/specs/2026-11-09-bot-factory.md (B6). The Jay app
# (Settings > Bots > New bot) prints this command with your handle filled in.
# Windows PowerShell 5.1 and PowerShell 7 both work; no admin rights needed,
# except ONE elevation prompt when a bot with a CLI provider or actions gets
# its separate model account (key isolation, see below).
#
# What it does: downloads the bot bundle to %USERPROFILE%\.jay-bots\<name>\,
# generates the bot's store key (never printed), asks for the provider API
# key with a hidden prompt (or reads it from the environment; never from an
# argument, so it stays out of the history), writes a settings file only you
# can read, registers a Scheduled Task that starts the bot when you log on,
# starts it and waits until the bot is connected. The bot then writes to you
# in Jay. Rerun with the same -Name to update: the identity is kept.
# -Remove stops and deletes it.
#
# The bot's private keys are created on THIS computer and never leave it.
# The bot runs only while this computer runs and you are logged on.
#
# Key isolation (spec docs/superpowers/specs/2026-12-09-spaces/
# arch-key-isolation.md 3.3): the bot folder holds state\ (store, bot.key,
# provider keys; readable only by you), work\ and login\<cli>\. A CLI
# provider or an action runs as a separate local account (jaymodel_<slug>)
# that may write only work\ and login\<cli>\ and is denied state\ and the
# settings; its random password is kept with DPAPI for you (state\model.pwd).
# That mechanism has not passed the isolation probe on a real Windows machine
# yet ($WindowsIsolationVerified = 0): until then a NEW bot with a CLI
# provider or actions is refused and an existing one keeps running visibly
# unisolated. -IsolationOnly sets the account up without starting the bot,
# for that verification (llm_bridge/test/isolation_windows_test.dart).
[CmdletBinding()]
param(
  [string]$Name,
  [string]$Owner,
  # The root owner's key fingerprint from the Jay app (BOT_OWNER_KEY,
  # arch-delegation.md 2.1): the bot pins exactly that key and refuses to
  # start on a mismatch. Without it the server's key is pinned unverified.
  # A rerun keeps it.
  [string]$OwnerKey,
  [ValidateSet('anthropic', 'openai', 'claude-cli', 'codex-cli', 'hermes')]
  [string]$Provider = 'anthropic',
  [string]$Api = 'https://api.jaychat.app',
  [string]$Model,
  [string]$Prompt,
  [string]$BaseUrl,
  [string]$HermesUrl,
  # Providers tried in order when the one before fails before it sent any
  # text (LLM_FALLBACK), comma-separated: anthropic, openai, claude-cli,
  # codex-cli; 'none' removes stored ones. A rerun keeps them. An unquoted
  # list (-Fallback codex-cli,anthropic) arrives as an array: also fine.
  [string[]]$Fallback,
  # members | owners: who besides you the bot answers in a group you are in
  # (default: members for API keys, owners for claude-cli/codex-cli).
  [ValidateSet('', 'members', 'owners')]
  [string]$GroupReplies = '',
  # Public bot (PUBLIC_DM=on): ANYONE may write to it in 1:1, within limits
  # per stranger, for all strangers and per other bot; strangers never run
  # actions or generate images; groups unchanged. A rerun keeps it,
  # -PublicDm:$false turns it off.
  [switch]$PublicDm,
  # Named commands the bot may run for its owners (LLM_ACTIONS):
  # 'name=command; name2=command2'; 'none' removes them.
  [string]$Actions,
  # Rescue bot for Hermes: actions status, restart (and logs with -LogFile)
  # for the Scheduled Task or service of this name; forces owners only.
  [string]$RescueHermes,
  [ValidateSet('task', 'service')]
  [string]$RescueKind = 'task',
  [string]$LogFile,
  [switch]$Remove,
  [switch]$Yes,
  [switch]$DryRun,
  # Set up the bot folder, the separate model account and its ACLs, but do
  # not register or start the bot: for verifying the key isolation on this
  # computer (see the header). Needs a CLI provider or -Actions.
  [switch]$IsolationOnly,
  # Test hook for the dry-run matrix.
  [string]$Arch
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2

# Spec arch-key-isolation 5 / AC-D9: set to 1 only in the commit that records
# a passing run of llm_bridge/test/isolation_windows_test.dart on a real
# Windows machine in docs/acceptance/key-isolation.md, together with
# windowsModelUserVerified in calltype_bot. A dry run never counts.
$WindowsIsolationVerified = 0
$IsWindowsHost = [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT

function Fail([string]$message) {
  Write-Host "jay-new-bot: $message" -ForegroundColor Red
  throw "jay-new-bot: $message"
}
function Note([string]$message) { if ($DryRun) { Write-Host "[dry-run] $message" } }

$bundleBase = if ($env:JAY_BOT_BUNDLE_BASE) { $env:JAY_BOT_BUNDLE_BASE } else { 'https://github.com/zcloudcz/Jay/releases/download/llm-bridge-latest' }
$botsDir = if ($env:JAY_BOTS_DIR) { $env:JAY_BOTS_DIR } else { Join-Path $env:USERPROFILE '.jay-bots' }

# --- validation ---------------------------------------------------------------
if (-not $Name) { Fail '-Name is required' }
if ($Name.Length -gt 40) { Fail '-Name is longer than 40 characters' }
if ($Name -match '[\x00-\x1f]') { Fail '-Name must not contain control characters' }
# Folder and task name: lower-case letters, digits and dashes only.
# Accented letters become their base letter first ("muj-bot", not "m-j-bot"),
# like the bash script.
$ascii = ($Name.Normalize([Text.NormalizationForm]::FormD) -replace '\p{Mn}', '')
$slug = ($ascii.ToLowerInvariant() -replace '[^a-z0-9]+', '-').Trim('-')
if ($slug.Length -gt 32) { $slug = $slug.Substring(0, 32).TrimEnd('-') }
if (-not $slug) { Fail '-Name must contain at least one letter or digit (a-z, 0-9)' }
$taskName = "Jay bot $slug"
$botDir = Join-Path $botsDir $slug
$settingsFile = Join-Path $botDir 'bot.env.json'
# K3 layout: state\ (store and key files, only you), work\ (the only folder
# the model writes), login\<cli>\ (the model's own CLI login).
$stateDir = Join-Path $botDir 'state'
$oldDataDir = Join-Path $botDir 'data'
$workDir = Join-Path $botDir 'work'
$loginDir = Join-Path $botDir 'login'
$pwdFile = Join-Path $stateDir 'model.pwd'
$botLogFile = Join-Path $botDir 'bot.log'
$errFile = Join-Path $botDir 'bot.err.log'
$bridge = if ($Provider -eq 'hermes') { 'hermes_bridge' } else { 'llm_bridge' }

$owners = @()
if (-not $Remove) {
  if (-not $Owner) { Fail '-Owner is required (your handle: Jay > Settings > Identity)' }
  $owners = @($Owner.ToUpperInvariant() -replace '\s', '' -split ',' | Where-Object { $_ })
  if ($owners.Count -eq 0) { Fail '-Owner is empty' }
  if ($OwnerKey) {
    $fpHex = ($OwnerKey.ToLowerInvariant() -replace '[\s:-]', '')
    if ($fpHex -notmatch '^[0-9a-f]{32}$') { Fail '-OwnerKey: not a key fingerprint (32 hex digits, from Jay > Settings > Bots)' }
    $OwnerKey = (($fpHex -split '(.{4})' | Where-Object { $_ }) -join ' ')
  }
  foreach ($h in $owners) {
    if ($h -notmatch '^CT-[A-Z0-9]{4}-[A-Z0-9]{4}$') { Fail "-Owner: '$h' is not a Jay handle (CT-XXXX-XXXX)" }
  }
  if ($Api -notmatch '^(https://|http://localhost|http://127\.0\.0\.1)') { Fail '-Api must be an https:// URL' }
  $Api = $Api.TrimEnd('/')
  if ($BaseUrl) {
    if ($Provider -ne 'openai') { Fail '-BaseUrl is only for -Provider openai' }
    if ($BaseUrl -notmatch '^https?://') { Fail '-BaseUrl must be an http(s) URL' }
    $BaseUrl = $BaseUrl.TrimEnd('/')
  }
  if ($HermesUrl -and $Provider -ne 'hermes') { Fail '-HermesUrl is only for -Provider hermes' }
  if ($GroupReplies -and $Provider -eq 'hermes') { Fail '-GroupReplies is not for -Provider hermes (Hermes answers owners only)' }
  # Spec 2026-11-27-bot-public-dm P11: the public mode lives in llm_bridge.
  if ($PublicDm -and $Provider -eq 'hermes') { Fail '-PublicDm is not for -Provider hermes (Hermes answers owners only)' }
  if ($PublicDm -and $RescueHermes) { Fail '-RescueHermes answers owners only; drop -PublicDm' }
  if ($PSBoundParameters.ContainsKey('Fallback') -and $Provider -eq 'hermes') {
    Fail '-Fallback is not for -Provider hermes (Hermes falls back between its models itself)'
  }
  # Spec 2026-11-12-llm-bridge-fallback-rescue A5.
  if (($PSBoundParameters.ContainsKey('Actions') -or $RescueHermes) -and $Provider -eq 'hermes') {
    Fail '-Actions and -RescueHermes are not for -Provider hermes'
  }
  if ($Actions -match '[\r\n]') { Fail '-Actions must be one line' }
  if ($LogFile) {
    if (-not $RescueHermes) { Fail '-LogFile is only for -RescueHermes' }
    if ($LogFile -match "['`";]") { Fail '-LogFile must not contain quotes or ;' }
  }
  if ($RescueHermes) {
    if ($RescueHermes -notmatch '^[A-Za-z0-9 ._\\-]{1,128}$') {
      Fail "-RescueHermes: '$RescueHermes' is not a Scheduled Task or service name (letters, digits, space . _ \ -)"
    }
    if ($PSBoundParameters.ContainsKey('GroupReplies') -and $GroupReplies -ne 'owners') {
      Fail "-RescueHermes answers owners only; drop -GroupReplies $GroupReplies"
    }
  }
}

$cpu = if ($Arch) { $Arch } else { $env:PROCESSOR_ARCHITECTURE }
# Windows on ARM runs x64 programs through its built-in emulation.
if ($cpu -notin @('AMD64', 'x64', 'ARM64', 'arm64')) { Fail "unsupported CPU '$cpu': use Docker or a 64-bit Windows" }

# --- helpers -------------------------------------------------------------------
function Get-OldSetting {
  if (Test-Path -LiteralPath $settingsFile) {
    return Get-Content -Raw -LiteralPath $settingsFile | ConvertFrom-Json
  }
  return $null
}
function Get-Old($settings, [string]$key) {
  if ($null -eq $settings) { return '' }
  $p = $settings.PSObject.Properties[$key]
  if ($null -eq $p) { return '' }
  return [string]$p.Value
}

function Read-OldFile([string]$path) {
  if (Test-Path -LiteralPath $path -PathType Leaf) { return ([IO.File]::ReadAllText($path)).Trim() }
  return ''
}
# Secret files: UTF-8 without BOM (5.1's Set-Content -Encoding UTF8 writes
# one, which would become part of the key). They inherit state\'s ACL.
function Write-SecretFile([string]$path, [string]$value) {
  [IO.File]::WriteAllText($path, $value, (New-Object Text.UTF8Encoding $false))
}
# A local account name has at most 20 characters: long slugs are cut and get
# a short hash, so two long names cannot share an account.
function Get-ModelUserName([string]$s) {
  $n = "jaymodel_$s"
  if ($n.Length -le 20) { return $n }
  $sha = [Security.Cryptography.SHA256]::Create()
  try { $h = -join ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($s))[0..1] | ForEach-Object { $_.ToString('x2') }) }
  finally { $sha.Dispose() }
  return "jaymodel_$($s.Substring(0, 6).TrimEnd('-'))_$h"
}
function Test-Elevated {
  if (-not $IsWindowsHost) { return $false }
  $id = [Security.Principal.WindowsIdentity]::GetCurrent()
  return ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}
# Runs $script as administrator: in this process when it is elevated, else
# in ONE elevated Windows PowerShell (UAC prompt). The script carries names
# and paths only; a password travels in a file, never in a command line.
function Invoke-Elevated([string]$script, [string]$what) {
  if (Test-Elevated) { & ([scriptblock]::Create($script)); return }
  $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes("`$ErrorActionPreference = 'Stop'`n$script"))
  Write-Host "Windows asks for administrator rights once: $what."
  $p = Start-Process -FilePath 'powershell.exe' -Verb RunAs -Wait -PassThru -WindowStyle Hidden `
    -ArgumentList @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encoded)
  if ($p.ExitCode -ne 0) { Fail "$what failed in the elevated PowerShell (exit $($p.ExitCode))" }
}
function Invoke-AclTool([string[]]$icaclsArgs) {
  & icacls.exe @icaclsArgs | Out-Null
  if ($LASTEXITCODE -ne 0) { Fail "icacls $($icaclsArgs -join ' ') failed (exit $LASTEXITCODE)" }
}
function Q([string]$v) { return "'" + ($v -replace "'", "''") + "'" }

function Stop-Bot {
  if ($DryRun) {
    Note "would stop the Scheduled Task '$taskName' and the bot process"
    return
  }
  $task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
  if ($task) { Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue }
  # The task runs a PowerShell loop that starts the exe; stop the exe too.
  $appDir = Join-Path $botDir 'app'
  Get-Process -ErrorAction SilentlyContinue |
    Where-Object { $_.Path -and $_.Path.StartsWith($appDir, [StringComparison]::OrdinalIgnoreCase) } |
    Stop-Process -Force -ErrorAction SilentlyContinue
  Start-Sleep -Milliseconds 500
}

# --- remove --------------------------------------------------------------------
if ($Remove) {
  Write-Host "Removing bot '$Name' ($taskName)."
  Stop-Bot
  if ($DryRun) {
    Note "would unregister the Scheduled Task '$taskName'"
  } else {
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
  }
  $delete = $false
  if ($Yes) {
    $delete = $true
  } elseif ($DryRun) {
    Note "would ask before deleting the identity in $botDir"
  } else {
    $answer = Read-Host "Also delete its identity and chat history ($botDir)? The handle stops working for good. [y/N]"
    $delete = $answer -match '^(y|yes|a|ano)$'
  }
  if ($delete) {
    # The model account goes with the identity (spec arch-key-isolation
    # 3.3): its read grants on the CLI folders first, then the account.
    $rmOld = Get-OldSetting
    $rmUser = Get-Old $rmOld 'MODEL_USER'
    if ($rmUser) {
      $rmGrants = @((Get-Old $rmOld 'SANDBOX_RO_PATHS') -split ';' | Where-Object { $_ })
      if ($DryRun) {
        foreach ($d in $rmGrants) { Note "would remove the grant of $rmUser on $d" }
        Note "would remove the local account $rmUser (administrator rights)"
      } else {
        foreach ($d in $rmGrants) { & icacls.exe $d /remove:g $rmUser /T /C /Q | Out-Null }
        $userList = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon\SpecialAccounts\UserList'
        Invoke-Elevated ("Remove-LocalUser -Name $(Q $rmUser) -ErrorAction SilentlyContinue`n" +
          "Remove-ItemProperty -Path $(Q $userList) -Name $(Q $rmUser) -ErrorAction SilentlyContinue") "removing the model account $rmUser"
      }
    }
    if ($DryRun) { Note "would delete $botDir" } else { Remove-Item -Recurse -Force -LiteralPath $botDir -ErrorAction SilentlyContinue }
    Write-Host "Deleted. The bot's identity is gone."
  } else {
    Write-Host "Task removed. Identity kept in $botDir."
    Write-Host "Run the setup command again with -Name '$Name' to bring the same bot back."
  }
  return
}

# --- provider chain (spec 2026-11-12-llm-bridge-fallback-rescue F1, F2, F12) --
# -Provider first, then every -Fallback in order, checked like the bridge's
# LLM_FALLBACK (a known id, no duplicate, not the primary).
$old = Get-OldSetting
$fallbacks = @()
if ($Provider -ne 'hermes') {
  $fbHint = ''
  if (-not $PSBoundParameters.ContainsKey('Fallback')) {
    $Fallback = Get-Old $old 'LLM_FALLBACK'
    $fbHint = " (stored in $($settingsFile): give -Fallback again, or -Fallback none)"
  }
  $fbRaw = ((@($Fallback) -join ',') -replace '\s', '').ToLowerInvariant()
  if ($fbRaw -eq 'none') { $fbRaw = '' }
  foreach ($f in @($fbRaw -split ',' | Where-Object { $_ })) {
    if ($f -notin @('anthropic', 'openai', 'claude-cli', 'codex-cli')) {
      Fail "-Fallback: '$f' is unknown; use anthropic, openai, claude-cli or codex-cli$fbHint"
    }
    if ($f -eq $Provider) { Fail "-Fallback: $f is already -Provider; list only the providers to try after it$fbHint" }
    if ($fallbacks -contains $f) { Fail "-Fallback: $f is listed twice$fbHint" }
    $fallbacks += $f
  }
}
$fallbackList = $fallbacks -join ','
$chain = @($Provider) + $fallbacks
$chainText = $chain -join ' -> '
if ($fallbackList) {
  Write-Host "Provider chain: $chainText (the next one answers when the one before fails before it sent any text)"
}

# --- secrets ---------------------------------------------------------------------
# K2: the key lives in state\bot.key; an older install kept it in the
# settings. Either keeps the identity.
$storeKey = Get-Old $old 'BOT_STORE_KEY'
if (-not $storeKey) { $storeKey = Read-OldFile (Join-Path $stateDir 'bot.key') }
if ($storeKey) {
  Note 'keeps the existing BOT_STORE_KEY (same identity)'
} elseif ($DryRun) {
  Note 'would generate BOT_STORE_KEY (32 random bytes, never printed)'
} else {
  $bytes = New-Object byte[] 32
  $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
  $rng.GetBytes($bytes)
  $rng.Dispose()
  $storeKey = [Convert]::ToBase64String($bytes)
}

# The API key of every API provider in the chain: from the environment, the
# stored settings, or a hidden prompt (never an argument). A fallback needs
# its key exactly like -Provider (spec F2).
$keys = [ordered]@{}
foreach ($p in $chain) {
  $keyVar = switch ($p) {
    'anthropic' { 'ANTHROPIC_API_KEY' }
    'openai' { 'OPENAI_API_KEY' }
    'hermes' { 'HERMES_API_KEY' }
    default { '' }
  }
  if (-not $keyVar) { continue }
  $role = if ($p -ne $Provider) { " for -Fallback $p" } else { '' }
  $apiKey = [Environment]::GetEnvironmentVariable($keyVar)
  if (-not $apiKey) { $apiKey = Get-Old $old $keyVar }
  if (-not $apiKey -and $p -eq 'hermes' -and (Get-Old $old 'HERMES_URL')) {
    $apiKey = Read-OldFile (Join-Path $stateDir 'provider.key')
  }
  if (-not $apiKey -and $p -ne 'hermes') {
    # provider.key belongs to the stored primary only: a switched provider
    # must not inherit another vendor's key.
    if ($p -eq $Provider) {
      if ((Get-Old $old 'LLM_PROVIDER') -eq $p) { $apiKey = Read-OldFile (Join-Path $stateDir 'provider.key') }
    } else {
      $apiKey = Read-OldFile (Join-Path $stateDir "$p.key")
    }
  }
  if (-not $apiKey) {
    # A local OpenAI-compatible server (Ollama, LM Studio) needs no key.
    $optional = ($p -eq $Provider -and $p -eq 'openai' -and $BaseUrl)
    if ($DryRun) {
      Note "would ask for $keyVar$role with a hidden prompt"
    } else {
      $hint = switch ($p) {
        'anthropic' { ' (https://platform.claude.com > API keys)' }
        'openai' { if ($optional) { ' (empty if the server needs none)' } else { ' (https://platform.openai.com/api-keys)' } }
        'hermes' { " (Hermes' API_SERVER_KEY)" }
      }
      $secure = Read-Host -AsSecureString "$keyVar$role$hint"
      $ptr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
      try { $apiKey = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr) }
      finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr) }
      if (-not $apiKey -and -not $optional) { Fail "$keyVar is needed$role" }
    }
  }
  $keys[$keyVar] = [string]$apiKey
}

# Keep earlier optional settings on a rerun unless given again.
if (-not $PSBoundParameters.ContainsKey('Model')) { $Model = Get-Old $old 'LLM_MODEL' }
if (-not $PSBoundParameters.ContainsKey('Prompt')) { $Prompt = Get-Old $old 'LLM_SYSTEM_PROMPT' }
if (-not $PSBoundParameters.ContainsKey('BaseUrl')) { $BaseUrl = Get-Old $old 'OPENAI_BASE_URL' }
# Only for -Provider openai: with an openai fallback a stored custom endpoint
# would make the bridge refuse to start (spec F3).
if ($Provider -ne 'openai') { $BaseUrl = '' }
if (-not $PSBoundParameters.ContainsKey('GroupReplies')) { $GroupReplies = Get-Old $old 'GROUP_REPLIES' }
if (-not $OwnerKey) { $OwnerKey = Get-Old $old 'BOT_OWNER_KEY' }
$publicDmOn = if ($PSBoundParameters.ContainsKey('PublicDm')) { [bool]$PublicDm } else { (Get-Old $old 'PUBLIC_DM') -eq 'on' }
if ($Provider -eq 'hermes' -or $RescueHermes) { $publicDmOn = $false }
if ($Provider -eq 'hermes') {
  if (-not $HermesUrl) { $HermesUrl = Get-Old $old 'HERMES_URL' }
  if (-not $HermesUrl) { $HermesUrl = 'http://127.0.0.1:8642' }
}
if ($Provider -eq 'openai' -and $BaseUrl -and -not $Model) {
  Fail '-Model is required with -BaseUrl (the endpoint decides which models exist)'
}

# --- actions (spec 2026-11-12-llm-bridge-fallback-rescue A5) -----------------
# The bridge runs these commands itself, without a shell; the model can only
# name them. -RescueHermes fills the Windows presets, -Actions adds more.
$actionsGiven = $PSBoundParameters.ContainsKey('Actions')
if (-not $actionsGiven) { $Actions = Get-Old $old 'LLM_ACTIONS' }
if ($Actions -eq 'none') { $Actions = '' }
if ($RescueHermes) {
  $n = $RescueHermes
  $ps = 'powershell.exe -NoProfile -NonInteractive -Command'
  if ($RescueKind -eq 'service') {
    $preset = "status=sc.exe query `"$n`"; restart=$ps `"Restart-Service -Name '$n'`""
  } else {
    $preset = "status=schtasks.exe /query /tn `"$n`" /v /fo list; restart=$ps `"schtasks.exe /end /tn '$n'; schtasks.exe /run /tn '$n'`""
  }
  if ($LogFile) {
    $preset += "; logs=$ps `"Get-Content -Tail 200 -LiteralPath '$LogFile'`""
  } else {
    Write-Host "Note: add -LogFile <Hermes log> for a 'logs' action."
  }
  $Actions = if ($actionsGiven -and $Actions) { "$preset; $Actions" } else { $preset }
  # A rescue bot must never act for anyone but its owners.
  $GroupReplies = 'owners'
  Write-Host 'Rescue bot: group replies: owners.'
}
# Not secret by contract (the bridge logs them too), so shown here.
if ($Actions) { Write-Host "Actions (run by the bot for its owners in 1:1 chats only): $Actions" }

# --- CLI providers: the owner's own, signed-in CLIs --------------------------------
# Every CLI of the chain (primary and fallbacks, spec F12) is found and
# checked the same way; their folders form one PATH prefix for run.ps1.
$sep = [IO.Path]::PathSeparator
$clis = @()
$prefixDirs = @()
foreach ($p in $chain) {
  if ($p -ne 'claude-cli' -and $p -ne 'codex-cli') { continue }
  $cli = if ($p -eq 'claude-cli') { 'claude' } else { 'codex' }
  $cliVar = if ($cli -eq 'claude') { 'CLAUDE_BIN' } else { 'CODEX_BIN' }
  $role = if ($p -ne $Provider) { " (needed by -Fallback $p)" } else { '' }
  # -CommandType Application: the .exe or .cmd, not a .ps1 shim the bot
  # could not start.
  $cmd = Get-Command $cli -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  $override = [Environment]::GetEnvironmentVariable($cliVar)
  if ($override) {
    # An explicit choice, e.g. a second install.
    if (-not (Test-Path -LiteralPath $override -PathType Leaf)) { Fail "$cliVar=$override is not a file$role" }
    $cliPath = $override
  }
  elseif ($cmd) { $cliPath = $cmd.Source }
  elseif ($DryRun) { $cliPath = "C:\Program Files\$cli\$cli.exe" }
  else {
    if ($cli -eq 'claude') {
      Fail "Claude Code (claude) is not installed$role. Install it (https://code.claude.com/docs/en/setup), run 'claude' once and sign in with your Claude account, then run this command again."
    }
    Fail "Codex CLI (codex) is not installed$role. Install it (https://developers.openai.com/codex/cli), run 'codex login', then run this command again."
  }
  # npm installs claude/codex as a .cmd shim that runs node.exe from PATH
  # (a native installer ships an .exe). Find that interpreter now and put
  # its folder first on the bot's PATH in run.ps1.
  $interp = ''
  if (Test-Path -LiteralPath $cliPath -PathType Leaf) {
    $isScript = $cliPath -match '\.(cmd|bat|ps1)$'
    if (-not $isScript) {
      $fs = [IO.File]::OpenRead($cliPath)
      try { $isScript = ($fs.ReadByte() -eq 35) -and ($fs.ReadByte() -eq 33) } finally { $fs.Dispose() } # '#!'
    }
    if ($isScript) {
      $head = (Get-Content -LiteralPath $cliPath -TotalCount 40) -join "`n"
      if ($head -match '^#!\S*env\s+(?:-S\s*)?([^\s-]\S*)') { $interp = $Matches[1] }
      elseif ($head -match '(?i)\bnode(\.exe)?\b') { $interp = 'node' }
    }
  }
  $cliDir = Split-Path -Parent $cliPath
  if ($interp) {
    $found = Get-Command $interp -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($found) { $prefixDirs += Split-Path -Parent $found.Source }
    elseif (-not (Test-Path -LiteralPath (Join-Path $cliDir "$interp.exe"))) {
      Fail "$cli at $cliPath runs '$interp', but '$interp' is not on your PATH$role. Install it (node: https://nodejs.org) so that '$interp' works in this terminal, then run this command again."
    }
  }
  $prefixDirs += $cliDir
  $clis += [pscustomobject]@{ Cli = $cli; Var = $cliVar; Path = $cliPath; Interp = $interp }
}
$servicePrefix = ''
if ($clis.Count -gt 0) {
  $servicePrefix = ($prefixDirs | Select-Object -Unique) -join $sep
  # The task inherits the user's PATH (machine + user); run.ps1 puts the
  # folders above in front of it.
  $basePath = @([Environment]::GetEnvironmentVariable('Path', 'Machine'), [Environment]::GetEnvironmentVariable('Path', 'User')) | Where-Object { $_ }
  if (-not $basePath) { $basePath = @('/usr/local/bin', '/usr/bin', '/bin') } # pwsh on Linux (tests)
  $servicePath = (@($servicePrefix) + $basePath) -join $sep
  $interpNames = @($clis | Where-Object { $_.Interp } | ForEach-Object { $_.Interp } | Select-Object -Unique)
  if ($DryRun) {
    $cliNames = @($clis | ForEach-Object { $_.Cli }) -join ' and '
    $needs = if ($clis.Count -eq 1) { 'needs' } else { 'need' }
    $interpNote = if ($interpNames.Count -gt 0) { " (includes the folder of $($interpNames -join ' and '), which $cliNames $needs)" } else { '' }
    Note "service PATH=$servicePath$interpNote"
  }
  # Start every CLI once with that PATH before anything is installed: a bot
  # that cannot start its CLI only answers every message with an error.
  foreach ($c in $clis) {
    if ($DryRun) {
      Note "would check that $($c.Cli) starts the way the bot starts it: $($c.Path) --version with that PATH"
      continue
    }
    $oldPath = $env:PATH
    $checkCode = 0
    $checkOut = ''
    try {
      $ErrorActionPreference = 'Continue' # a CLI may write to stderr and still succeed
      $env:PATH = $servicePath
      $checkOut = (& $c.Path --version 2>&1 | Out-String).Trim()
      $checkCode = $LASTEXITCODE
    } catch {
      $checkOut = $_.Exception.Message
      $checkCode = -1
    } finally {
      $env:PATH = $oldPath
      $ErrorActionPreference = 'Stop'
    }
    if ($checkCode -ne 0) {
      if ($c.Interp) {
        Fail "$($c.Interp) (or something it needs) is not found in the bot's PATH ($servicePath): '$($c.Cli) --version' failed with exit $($checkCode): $checkOut. Install $($c.Interp) in a standard place, or make sure '$($c.Interp)' works from that PATH, then run this command again."
      }
      Fail "$($c.Cli) at $($c.Path) does not start with the bot's PATH ($servicePath): '$($c.Cli) --version' failed with exit $($checkCode): $checkOut"
    }
    Write-Host "Checked: $($c.Cli) starts with the bot's PATH."
  }
  foreach ($c in $clis) {
    if (-not $DryRun) {
      $statusArgs = if ($c.Cli -eq 'claude') { @('auth', 'status') } else { @('login', 'status') }
      & $c.Path @statusArgs *> $null
      if ($LASTEXITCODE -ne 0) {
        Write-Host "Warning: '$($c.Cli) $($statusArgs -join ' ')' says you are not signed in. Sign in first, or the bot will answer with an error." -ForegroundColor Yellow
      }
    }
    Write-Host "Using your own $($c.Cli) at $($c.Path) (personal use only; Jay never sees your login)."
  }
  # Spec 2026-11-09-bot-access A7: Windows has no sandbox for the CLI in
  # this setup, and group members could make the bot run it. (Spec F8: the
  # default is owners when any provider of the chain is a CLI.)
  $cliNames = @($clis | ForEach-Object { $_.Cli }) -join ' and '
  if ($GroupReplies -eq 'members' -or $publicDmOn) {
    $who = if ($publicDmOn) { 'anyone who writes to it' } else { 'group members' }
    $off = if ($publicDmOn) { ' and -PublicDm:$false' } else { '' }
    Write-Host "WARNING: $who can make this bot run your $cliNames, and there is no sandbox on Windows." -ForegroundColor Yellow
    Write-Host "  Run the bot under a separate Windows user, or use -GroupReplies owners$off. See infra/bots/README.md." -ForegroundColor Yellow
  }
  if ($publicDmOn) {
    Write-Host "WARNING: $cliNames uses your personal subscription; the vendors' terms cover your own use, not strangers. Use an API key (-Provider anthropic or openai) for a public bot." -ForegroundColor Yellow
  }
}
# Delegation (arch-delegation.md 2.1): which owner key the bot will pin.
if ($OwnerKey) {
  Write-Host "Root owner: $($owners[0]) with key $OwnerKey (verified pin; the bot refuses to start if the server returns another key)."
} else {
  Write-Host "Root owner: $($owners[0]) (key pinned unverified at the first start; confirm with: llm_bridge.exe --owner-confirm <fingerprint>, or rerun with -OwnerKey)."
}
# Spec 2026-11-27-bot-public-dm: say plainly what a public bot costs.
if ($publicDmOn) {
  Write-Host 'Public 1:1: on (anyone can write to the bot; per stranger 20/h, all strangers 200/day, other bots 5/h; strangers never run actions or generate images; groups unchanged).'
  Write-Host "WARNING: every stranger's message is answered from YOUR key or plan. Change the limits in $settingsFile (LLM_PUBLIC_RATE, LLM_PUBLIC_DAILY, LLM_PUBLIC_BOT_RATE; kept on a rerun)." -ForegroundColor Yellow
}

# --- key isolation (spec arch-key-isolation 2.0, 3.3) ------------------------------
# A model process (CLI provider or action) runs as the separate model account
# once that mechanism is verified. Until then a NEW bot with one is refused
# (the bridge would refuse to start it anyway, exit 78) and an existing bot
# keeps running unisolated, visibly, instead of silently stopping.
$hasModelProcess = ($clis.Count -gt 0) -or [bool]$Actions
$oldStore = (Test-Path -LiteralPath (Join-Path $stateDir 'bot.store')) -or (Test-Path -LiteralPath (Join-Path $oldDataDir 'bot.store'))
if ($IsolationOnly -and -not $hasModelProcess) { Fail '-IsolationOnly needs a CLI provider (claude-cli, codex-cli) or -Actions' }
$isolate = $hasModelProcess -and (($WindowsIsolationVerified -eq 1) -or $IsolationOnly)
if ($hasModelProcess -and -not $isolate) {
  $what = @()
  if ($clis.Count -gt 0) { $what += 'a CLI provider (' + (@($clis | ForEach-Object { $_.Cli }) -join ', ') + ')' }
  if ($Actions) { $what += 'actions' }
  $what = $what -join ' and '
  if (-not $oldStore) {
    Fail "$what cannot be isolated from the bot's keys on Windows yet (the separate model account has not passed the isolation probe on a real Windows machine), so a new bot with them is refused. Use an API provider (-Provider anthropic or openai) without -Actions, or run the bot on Linux (see infra/bots/README.md, 'Key isolation')."
  }
  Write-Host "WARNING: this bot runs UNISOLATED: $what can read the bot's keys (the Windows model account is not verified yet). Agent tools and model-driven secrets stay off." -ForegroundColor Yellow
}
# Hermes (spec arch-key-isolation 2.2): a Hermes on this machine runs as
# your user and can read the bot's keys. Windows has no verified way to
# tell or separate the two yet, so the bridge refuses a NEW store next to a
# local Hermes (exit 78); refuse it here before anything is written. An
# existing bot keeps running unisolated, visibly.
if ($Provider -eq 'hermes') {
  $hermesHost = ([Uri]$HermesUrl).Host.Trim('[', ']')
  if ($hermesHost -match '^(localhost|127\..*|::1|0\.0\.0\.0)$') {
    if (-not $oldStore) {
      Fail "a new bot next to a Hermes on this Windows machine cannot be separated from it yet (Hermes runs as your user and could read the bot's keys). Use a Hermes on another machine (-HermesUrl), the container recipe infra/bots/hermes-isolated.compose.yml, or Linux with --bridge-user."
    }
    Write-Host "WARNING: this bot runs UNISOLATED: Hermes runs as your user and can read the bot's keys. Form secrets and agent tools stay off." -ForegroundColor Yellow
  }
}
$modelUser = ''
$roGrants = @()
if ($isolate) {
  $modelUser = Get-Old $old 'MODEL_USER'
  if (-not $modelUser) { $modelUser = Get-ModelUserName $slug }
  # Read access for the model account to the CLI and interpreter folders in
  # your profile (Program Files is readable by every user already). The
  # bridge refuses a grant that covers state\ (K10).
  $profileRoot = $env:USERPROFILE.TrimEnd('\', '/')
  foreach ($d in @($prefixDirs | Select-Object -Unique)) {
    $dirs = @($d)
    $item = Get-Item -LiteralPath $d -ErrorAction SilentlyContinue
    if ($item -and $item.PSObject.Properties['Target'] -and $item.Target) { $dirs += @($item.Target) }
    foreach ($c in $clis) {
      $ci = Get-Item -LiteralPath $c.Path -ErrorAction SilentlyContinue
      if ($ci -and (Split-Path -Parent $c.Path) -eq $d -and $ci.PSObject.Properties['Target'] -and $ci.Target) {
        $dirs += @($ci.Target | ForEach-Object { Split-Path -Parent $_ })
      }
    }
    foreach ($x in $dirs) {
      if ($x -and $x.StartsWith("$profileRoot", [StringComparison]::OrdinalIgnoreCase) -and $roGrants -notcontains $x) { $roGrants += $x }
    }
  }
}

if ($IsolationOnly) {
  Write-Host "Setting up the key isolation of bot '$Name' ($chainText, no Scheduled Task) in $botDir"
} else {
  Write-Host "Setting up bot '$Name' for $($owners -join ',') ($chainText, Scheduled Task) in $botDir"
}

# --- bundle -----------------------------------------------------------------------
$asset = "jay-$($bridge -replace '_', '-')-windows-x64.zip"
$url = "$bundleBase/$asset"
if ($DryRun) {
  Note "would download $url and check it against $bundleBase/SHA256SUMS"
  Stop-Bot
  Note "would unpack it to $botDir\app (replacing an older version)"
} else {
  # Windows PowerShell 5.1 defaults to TLS 1.0, which GitHub refuses.
  [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
  New-Item -ItemType Directory -Force -Path $botDir | Out-Null
  $tmp = Join-Path ([IO.Path]::GetTempPath()) ("jay-bot-" + [Guid]::NewGuid())
  New-Item -ItemType Directory -Path $tmp | Out-Null
  try {
    Write-Host "Downloading $asset ..."
    $zip = Join-Path $tmp $asset
    $sums = Join-Path $tmp 'SHA256SUMS'
    $ProgressPreference = 'SilentlyContinue' # 5.1's progress bar makes downloads very slow
    Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $zip
    Invoke-WebRequest -UseBasicParsing -Uri "$bundleBase/SHA256SUMS" -OutFile $sums
    $line = Get-Content -LiteralPath $sums | Where-Object { $_ -match "\s\*?$([regex]::Escape($asset))$" } | Select-Object -First 1
    if (-not $line) { Fail "$asset is not listed in SHA256SUMS" }
    $want = ($line -split '\s+')[0].ToLowerInvariant()
    $have = (Get-FileHash -Algorithm SHA256 -LiteralPath $zip).Hash.ToLowerInvariant()
    if ($want -ne $have) { Fail "checksum mismatch for $asset (download damaged?); nothing was changed" }
    $app = Join-Path $botDir 'app'
    $newApp = Join-Path $tmp 'app'
    Expand-Archive -LiteralPath $zip -DestinationPath $newApp -Force
    # Only now, with a verified bundle, stop a running bot (an update keeps
    # the old bot running when the download fails).
    Stop-Bot
    if (Test-Path -LiteralPath $app) { Remove-Item -Recurse -Force -LiteralPath $app }
    Move-Item -LiteralPath $newApp -Destination $app
  } finally {
    Remove-Item -Recurse -Force -LiteralPath $tmp -ErrorAction SilentlyContinue
  }
}

# --- settings + start wrapper -----------------------------------------------------------
# K2: the bridges read their secrets from files in state\ (bot.key,
# provider.key for -Provider, <provider>.key for a fallback); the settings
# file holds none.
$secretFiles = $true
$keyFiles = [ordered]@{}
$settings = [ordered]@{
  CALLTYPE_API_URL = $Api
  BOT_STORE_PATH   = (Join-Path $stateDir 'bot.store')
  ALLOWED_HANDLES  = ($owners -join ',')
  BOT_DISPLAY_NAME = $Name
}
if ($OwnerKey) { $settings.BOT_OWNER_KEY = $OwnerKey }
if ($secretFiles) {
  $settings.BOT_STORE_KEY_FILE = Join-Path $stateDir 'bot.key'
  $keyFiles[$settings.BOT_STORE_KEY_FILE] = $storeKey
  $settings.JAY_BOT_DIR = $botDir
} else {
  $settings.BOT_STORE_KEY = $storeKey
}
if ($Provider -eq 'hermes') {
  $settings.HERMES_URL = $HermesUrl
  if ($keys.Contains('HERMES_API_KEY') -and $keys['HERMES_API_KEY']) {
    $settings.HERMES_API_KEY_FILE = Join-Path $stateDir 'provider.key'
    $keyFiles[$settings.HERMES_API_KEY_FILE] = $keys['HERMES_API_KEY']
  }
} else {
  $settings.LLM_PROVIDER = $Provider
  if ($fallbackList) { $settings.LLM_FALLBACK = $fallbackList }
  if ($Model) { $settings.LLM_MODEL = $Model }
  if ($Prompt) { $settings.LLM_SYSTEM_PROMPT = $Prompt }
  foreach ($k in $keys.Keys) {
    if (-not $keys[$k]) { continue }
    $prov = if ($k -eq 'ANTHROPIC_API_KEY') { 'anthropic' } else { 'openai' }
    if ($prov -eq $Provider) {
      $settings.LLM_API_KEY_FILE = Join-Path $stateDir 'provider.key'
      $keyFiles[$settings.LLM_API_KEY_FILE] = $keys[$k]
    } else {
      $f = Join-Path $stateDir "$prov.key"
      $settings["$($k)_FILE"] = $f
      $keyFiles[$f] = $keys[$k]
    }
  }
  if ($BaseUrl) { $settings.OPENAI_BASE_URL = $BaseUrl }
  if ($GroupReplies) { $settings.GROUP_REPLIES = $GroupReplies }
  foreach ($c in $clis) { $settings[$c.Var] = $c.Path }
  if ($Actions) { $settings.LLM_ACTIONS = $Actions }
  # An operator's own ISOLATION choice survives a rerun; the script never
  # writes ISOLATION=unisolated by itself (spec 2.0).
  $isolationSetting = Get-Old $old 'ISOLATION'
  if ($isolationSetting) { $settings.ISOLATION = $isolationSetting }
  if ($isolate) {
    $settings.ISOLATION_BACKEND = 'windows-user'
    $settings.MODEL_USER = $modelUser
    $settings.MODEL_PASSWORD_FILE = $pwdFile
    if ($roGrants.Count -gt 0) { $settings.SANDBOX_RO_PATHS = $roGrants -join ';' }
  }
  if ($publicDmOn) {
    $settings.PUBLIC_DM = 'on'
    # Limits the owner tuned by hand in the settings survive a rerun.
    foreach ($k in @('LLM_PUBLIC_RATE', 'LLM_PUBLIC_DAILY', 'LLM_PUBLIC_BOT_RATE')) {
      $v = Get-Old $old $k
      if ($v) { $settings[$k] = $v }
    }
  }
}

$runFile = Join-Path $botDir 'run.ps1'
$exeName = "$bridge.exe"
if ($DryRun) {
  if ((Test-Path -LiteralPath $oldDataDir) -and -not (Test-Path -LiteralPath $stateDir)) { Note "would move $oldDataDir to $stateDir (same identity)" }
  Note "would set the ACL of $botDir (you and SYSTEM only) and of $stateDir (only you)"
  if ($secretFiles) {
    Note "would write $(Join-Path $stateDir 'bot.key')$(if ($keyFiles.Count -gt 1) { ' and the API key files' }) (only you, values hidden); no secret in $settingsFile"
  }
  if ($isolate) {
    Note "would create the local account $modelUser (administrator rights, one prompt): member of Users, hidden from the sign-in screen, password never expires, profile never loaded"
    Note "would write $pwdFile (its random password, DPAPI-protected for you)"
    Note "would deny $modelUser all access to $stateDir, $settingsFile and $runFile"
    Note "would grant $modelUser Modify on $workDir"
    foreach ($c in $clis) { Note "would grant $modelUser Modify on $(Join-Path $loginDir $c.Cli) (its own $($c.Cli) login, K9)" }
    foreach ($d in $roGrants) { Note "would grant $modelUser read on $d" }
    Note "ISOLATION_BACKEND=windows-user MODEL_USER=$modelUser"
  }
  Note "would write $settingsFile (readable only by you): settings and secrets, values hidden"
  Note "would write $runFile (loads the settings, starts app\bin\$exeName, restarts it unless the settings are wrong$(if ($servicePrefix) { ", PATH starts with $servicePrefix" }))"
} else {
  # K3: an older install kept the store in data\.
  if ((Test-Path -LiteralPath $oldDataDir) -and -not (Test-Path -LiteralPath $stateDir)) {
    Move-Item -LiteralPath $oldDataDir -Destination $stateDir
  }
  foreach ($d in @($stateDir, $workDir)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
  # K6 on Windows: the bot folder for you and SYSTEM, state\ for you only.
  $me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
  Invoke-AclTool @($botDir, '/inheritance:r', '/grant:r', "*$($me):(OI)(CI)F", '*S-1-5-18:(OI)(CI)F')
  Invoke-AclTool @($stateDir, '/inheritance:r', '/grant:r', "*$($me):(OI)(CI)F")
  foreach ($f in $keyFiles.Keys) { Write-SecretFile $f $keyFiles[$f] }
  if ($isolate) {
    # The model account (spec 3.3): created or reset only when it or its
    # password file is missing, so a rerun asks for no elevation.
    $exists = [bool](Get-LocalUser -Name $modelUser -ErrorAction SilentlyContinue)
    if (-not $exists -or -not (Test-Path -LiteralPath $pwdFile)) {
      $bytes = New-Object byte[] 24
      $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
      $rng.GetBytes($bytes)
      $rng.Dispose()
      # Base64 plus one of each class: passes the complexity policy.
      $password = [Convert]::ToBase64String($bytes) + 'a1A!'
      $handoff = Join-Path $stateDir ('account-' + [Guid]::NewGuid() + '.tmp')
      try {
        Write-SecretFile $handoff $password
        # The elevated PowerShell may run as another administrator account:
        # it reads the password from this file (you and Administrators,
        # deleted right after), never from its command line.
        Invoke-AclTool @($handoff, '/grant', '*S-1-5-32-544:(R,D)')
        $userList = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon\SpecialAccounts\UserList'
        Invoke-Elevated (@(
            "`$pw = ConvertTo-SecureString ([IO.File]::ReadAllText($(Q $handoff))) -AsPlainText -Force",
            "Remove-Item -Force -LiteralPath $(Q $handoff)",
            "`$u = Get-LocalUser -Name $(Q $modelUser) -ErrorAction SilentlyContinue",
            "if (`$u) { Set-LocalUser -Name $(Q $modelUser) -Password `$pw -PasswordNeverExpires `$true -AccountNeverExpires }",
            "else { New-LocalUser -Name $(Q $modelUser) -Password `$pw -PasswordNeverExpires -UserMayNotChangePassword -AccountNeverExpires -Description 'Jay bot model account (jay-new-bot.ps1)' | Out-Null }",
            # CreateProcessWithLogonW logs on interactively: the Users group
            # carries that right by default.
            "try { Add-LocalGroupMember -SID 'S-1-5-32-545' -Member $(Q $modelUser) } catch { if (`$_.FullyQualifiedErrorId -notlike 'MemberExists*') { throw } }",
            "New-Item -Path $(Q $userList) -Force | Out-Null",
            "New-ItemProperty -Path $(Q $userList) -Name $(Q $modelUser) -Value 0 -PropertyType DWord -Force | Out-Null"
          ) -join "`n") "creating the model account $modelUser"
        # DPAPI (CurrentUser): only you can decrypt it; the bridge's logon
        # helper reads it, the model account cannot.
        ConvertTo-SecureString $password -AsPlainText -Force | ConvertFrom-SecureString | Set-Content -LiteralPath $pwdFile -Encoding Ascii
      } finally {
        Remove-Item -Force -LiteralPath $handoff -ErrorAction SilentlyContinue
        $password = $null
      }
    }
    Invoke-AclTool @($stateDir, '/deny', "$($modelUser):(OI)(CI)F")
    Invoke-AclTool @($workDir, '/grant', "$($modelUser):(OI)(CI)M")
    foreach ($c in $clis) {
      # K9: the model's own CLI login, never your profile's. First setup
      # copies only the credential file of your own login.
      $ld = Join-Path $loginDir $c.Cli
      $fresh = -not (Test-Path -LiteralPath $ld)
      New-Item -ItemType Directory -Force -Path $ld | Out-Null
      Invoke-AclTool @($ld, '/grant', "$($modelUser):(OI)(CI)M")
      $src = if ($c.Cli -eq 'claude') { Join-Path $env:USERPROFILE '.claude\.credentials.json' }
      else { Join-Path $(if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $env:USERPROFILE '.codex' }) 'auth.json' }
      $var = if ($c.Cli -eq 'claude') { 'CLAUDE_CONFIG_DIR' } else { 'CODEX_HOME' }
      if ($fresh -and (Test-Path -LiteralPath $src)) {
        Copy-Item -LiteralPath $src -Destination (Join-Path $ld (Split-Path -Leaf $src))
        Write-Host "$($c.Cli): copied your login into $ld (the model's own login folder)."
      } elseif ($fresh) {
        $signIn = if ($c.Cli -eq 'claude') { 'claude' } else { 'codex login' }
        Write-Host "$($c.Cli): sign the bot in once: `$env:$var = '$ld'; $signIn" -ForegroundColor Yellow
      }
    }
    foreach ($d in $roGrants) { Invoke-AclTool @($d, '/grant', "$($modelUser):(OI)(CI)RX") }
  }
  $settings | ConvertTo-Json | Set-Content -LiteralPath $settingsFile -Encoding UTF8
  # Only the current user may read the settings (no inherited access).
  & icacls.exe $settingsFile /inheritance:r /grant:r "$($env:USERNAME):(F)" | Out-Null
  if ($isolate) { Invoke-AclTool @($settingsFile, '/deny', "$($modelUser):F") }
  $quotedDir = $botDir -replace "'", "''"
  # The CLI providers start a CLI (and node for an npm .cmd shim): put the
  # folders checked above in front of the task's PATH.
  $pathLine = if ($servicePrefix) { "`$env:PATH = '$($servicePrefix -replace "'", "''")' + [IO.Path]::PathSeparator + `$env:PATH" } else { '' }
  @"
# Generated by jay-new-bot.ps1: starts the bot '$slug' with its settings.
`$dir = '$quotedDir'
$pathLine
`$settings = Get-Content -Raw -LiteralPath (Join-Path `$dir 'bot.env.json') | ConvertFrom-Json
foreach (`$p in `$settings.PSObject.Properties) { [Environment]::SetEnvironmentVariable(`$p.Name, [string]`$p.Value, 'Process') }
`$exe = Join-Path `$dir 'app\bin\$exeName'
while (`$true) {
  # stdout/stderr of the latest run (a file per stream, overwritten on restart).
  `$p = Start-Process -FilePath `$exe -NoNewWindow -PassThru -Wait ``
    -RedirectStandardOutput (Join-Path `$dir 'bot.log') -RedirectStandardError (Join-Path `$dir 'bot.err.log')
  # 78 = configuration error: restarting cannot fix it.
  if (`$p.ExitCode -eq 78) { break }
  Start-Sleep -Seconds 10
}
"@ | Set-Content -LiteralPath $runFile -Encoding UTF8
  if ($isolate) { Invoke-AclTool @($runFile, '/deny', "$($modelUser):F") }
}

if ($IsolationOnly) {
  Write-Host ''
  Write-Host "Key isolation for '$Name' is set up; the bot was not registered or started."
  Write-Host "Verify it (src/bots/llm_bridge): `$env:JAY_WINDOWS_BOT_DIR = '$botDir'; dart test test/isolation_windows_test.dart"
  return
}

# --- Scheduled Task ------------------------------------------------------------------------
$user = "$env:USERDOMAIN\$env:USERNAME"
if ($DryRun) {
  Note "would register the Scheduled Task '$taskName' (at logon of $user, no time limit) and start it"
  Note "would wait for 'Connected.' in $botLogFile and print the handle and invite"
  return
}
$action = New-ScheduledTaskAction -Execute 'powershell.exe' `
  -Argument "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$runFile`""
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
$taskSettings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
  -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
$principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Settings $taskSettings `
  -Principal $principal -Description "Jay bot '$Name' (jay-new-bot.ps1)" -Force | Out-Null
foreach ($f in @($botLogFile, $errFile)) { if (Test-Path -LiteralPath $f) { Remove-Item -Force -LiteralPath $f } }
Start-ScheduledTask -TaskName $taskName

Write-Host 'Starting ...'
$out = ''
$ok = $false
for ($i = 0; $i -lt 90; $i++) {
  Start-Sleep -Seconds 1
  $out = if (Test-Path -LiteralPath $botLogFile) { Get-Content -Raw -LiteralPath $botLogFile } else { '' }
  if ($out -match 'Connected\.') { $ok = $true; break }
  $err = if (Test-Path -LiteralPath $errFile) { Get-Content -Raw -LiteralPath $errFile } else { '' }
  if ($err -and $err.Trim()) { Write-Host $err -ForegroundColor Red; break }
}
if (-not $ok) {
  Stop-Bot
  Fail "the bot did not start (log: $botLogFile, $errFile)"
}
$handle = [regex]::Match($out, 'CT-[A-Z0-9]{4}-[A-Z0-9]{4}').Value
$invite = [regex]::Match($out, 'ct://\S+').Value
Write-Host ''
Write-Host "Bot '$Name' is running."
if ($handle) { Write-Host "  Handle: $handle" }
if ($invite) { Write-Host "  Invite: $invite" }
if ($Provider -eq 'hermes') {
  Write-Host 'Open Jay and add the bot by its handle (or paste the invite).'
} else {
  Write-Host 'Check Jay: the bot just wrote to you (first start only). Reply to it to start chatting.'
}
Write-Host 'Update: run the same command again. Remove: add -Remove.'

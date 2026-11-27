<#
.SYNOPSIS
    SQL Server CPU Benchmark Tool
.DESCRIPTION
    Benchmarks SQL Server CPU performance across different servers.
    Collects hardware/software metadata from the SQL Server host and runs CPU-intensive
    T-SQL workloads with fixed, hardware-independent sizes (-WorkloadSize), so every
    server processes exactly the same data. Each test runs -Repeat times; the median is
    reported together with min/max and the coefficient of variation.
    A failing test is recorded as a Failed row and the run continues; the CSV is always written.
    Requires SQL Server 2016 SP2 (13.0.5026) or later and the SqlServer (or SQLPS) module.
.PARAMETER ServerInstance
    SQL Server instance name (default: localhost). Examples: SERVER1, SERVER1\INST1, tcp:host,1433
.PARAMETER Database
    Database to use for benchmarks (default: tempdb). All benchmark objects are #temp tables.
.PARAMETER WorkloadSize
    Fixed workload preset: Small, Medium (default) or Large. Sizes do not depend on the hardware,
    so results from different servers are comparable only when they used the same preset.
.PARAMETER Repeat
    Number of measured repetitions per test (1-20, default 3). The median is reported.
.PARAMETER DurationSeconds
    DEPRECATED. This parameter never controlled the run time. When specified without -WorkloadSize
    it is mapped to a preset: 1-30 = Small, 31-120 = Medium, more than 120 = Large.
    When -WorkloadSize is also specified, -DurationSeconds is ignored.
.PARAMETER OutputPath
    Folder for the results CSV (default: current directory). Created if it does not exist.
    The file is named <EC2InstanceType>_SqlCpuBenchmark_<ServerName>_<yyyyMMdd_HHmmss>.csv,
    for example r8i.xlarge_SqlCpuBenchmark_SQL01_20261011_103015.csv.
.PARAMETER QueryTimeout
    Timeout in seconds for each benchmark batch (default 3600, 0 = no timeout).
    Raise it (or use 0) for -WorkloadSize Large with a high -Repeat on slow servers.
.PARAMETER Credential
    SQL Server authentication credential. Windows authentication is used when omitted.
.PARAMETER EC2InstanceType
    EC2 instance type to record (for example r6i.24xlarge). The instance metadata service is only
    queried when the benchmark runs on the SQL Server host itself, so pass this for remote targets.
    The value is also used as the prefix of the CSV file name (<EC2InstanceType>_SqlCpuBenchmark_...).
.PARAMETER SkipWarmup
    Skip the warmup phase before running benchmarks
.PARAMETER IncludeSortTest
    Include in-memory sort benchmark (numeric, string, and multi-key sorts)
.PARAMETER IncludeIndexTest
    Include index seek/scan benchmark (clustered seeks, non-clustered seeks, range scans, full scans)
.PARAMETER IncludeConcurrencyTest
    Include the multi-session test: the integer CPU loop runs concurrently in 1, physical-core and
    logical-CPU sessions with a synchronized start. Reports aggregate iterations/sec and scaling efficiency.
.PARAMETER TrustServerCertificate
    Trust the server certificate without validation. Needed with the SqlServer module v22+
    (which defaults to Encrypt=Mandatory) when the server uses a self-signed certificate.
.PARAMETER PassThru
    Return an object with HardwareInfo, SqlInfo, Results, CsvPath and RunId.
.EXAMPLE
    .\Invoke-SqlCpuBenchmark.ps1 -ServerInstance "SERVER1"
.EXAMPLE
    .\Invoke-SqlCpuBenchmark.ps1 -ServerInstance "SERVER1\INST1" -OutputPath "C:\Results"
.EXAMPLE
    .\Invoke-SqlCpuBenchmark.ps1 -ServerInstance "SERVER1" -WorkloadSize Large -Repeat 5 -IncludeSortTest -IncludeIndexTest
.EXAMPLE
    .\Invoke-SqlCpuBenchmark.ps1 -ServerInstance "sql01.contoso.com" -Credential (Get-Credential) -TrustServerCertificate -EC2InstanceType "r6i.24xlarge"
.EXAMPLE
    $run = .\Invoke-SqlCpuBenchmark.ps1 -ServerInstance "SERVER1" -IncludeConcurrencyTest -PassThru
    $run.Results | Format-Table TestName, Status, MetricValue, MetricUnit
#>

[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateNotNullOrEmpty()]
    [string]$ServerInstance = "localhost",

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$Database = "tempdb",

    [Parameter()]
    [ValidateSet('Small', 'Medium', 'Large')]
    [string]$WorkloadSize = "Medium",

    [Parameter()]
    [ValidateRange(1, 20)]
    [int]$Repeat = 3,

    [Parameter()]
    [ValidateRange(1, 86400)]
    [int]$DurationSeconds,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$OutputPath = ".",

    [Parameter()]
    [ValidateRange(0, 65535)]
    [int]$QueryTimeout = 3600,

    [Parameter()]
    [System.Management.Automation.PSCredential]
    [System.Management.Automation.Credential()]
    $Credential = [System.Management.Automation.PSCredential]::Empty,

    [Parameter()]
    [string]$EC2InstanceType = "",

    [Parameter()]
    [switch]$SkipWarmup,

    [Parameter()]
    [switch]$IncludeSortTest,

    [Parameter()]
    [switch]$IncludeIndexTest,

    [Parameter()]
    [switch]$IncludeConcurrencyTest,

    [Parameter()]
    [switch]$TrustServerCertificate,

    [Parameter()]
    [switch]$PassThru
)

$script:BenchmarkVersion = '2.0'
$script:BoundParams = $PSBoundParameters
$script:SqlBaseParams = @{}

# CSV column order: the 22 legacy columns first (unchanged order), then the v2.0 columns.
$script:CsvColumns = @(
    # Legacy columns (v1.0 layout)
    'Timestamp', 'MachineName', 'EC2InstanceType', 'CpuModel', 'LogicalCPUs', 'PhysicalCores', 'Sockets',
    'SmtEnabled', 'NumaNodes', 'PhysicalMemoryMB', 'SqlVersion', 'SqlEdition', 'MAXDOP', 'TestName',
    'Iterations', 'RowCount', 'SqlElapsedMs', 'ClientElapsedMs', 'IterationsPerSec', 'RowsPerSec',
    'ThroughputMBps', 'DurationSeconds',
    # Run identity and status
    'RunId', 'RunTimestamp', 'ServerName', 'WorkloadSize', 'Repeat', 'Status', 'ErrorMessage',
    # Metric
    'MetricName', 'MetricValue', 'MetricUnit', 'HigherIsBetter', 'MetricMin', 'MetricMax', 'MetricCVPct',
    'SeeksPerSec', 'SqlElapsedUs',
    # Test detail
    'TestMaxDop', 'ForcedParallelPlan', 'Sessions', 'ScalingEfficiencyPct', 'DataSizeMB', 'CompressionRatio',
    # Sort sub-metrics
    'NumericSortMs', 'StringSortMs', 'MultiKeySortMs',
    # Index sub-metrics
    'SeekIterations', 'ClusteredSeekMs', 'NonClusteredSeekMs', 'RangeScanMs', 'FullScanMs',
    # Context
    'CpuClockSpeedMHz', 'CoresPerSocket', 'Collation', 'CostThreshold', 'PowerPlan', 'VirtualMachineType',
    'ResourceGovernorMaxDop', 'PreRunSqlCpuPct', 'PreRunSystemIdlePct', 'PreRunActiveRequests',
    'SqlMajorVersion', 'HostPlatform', 'HardwareInfoSource', 'BenchmarkVersion'
)

# Columns that belong to a single test result (everything else is run-level context).
$script:ResultColumns = @(
    'TestName', 'Iterations', 'RowCount', 'SqlElapsedMs', 'ClientElapsedMs', 'IterationsPerSec', 'RowsPerSec',
    'ThroughputMBps', 'Status', 'ErrorMessage', 'MetricName', 'MetricValue', 'MetricUnit', 'HigherIsBetter',
    'MetricMin', 'MetricMax', 'MetricCVPct', 'SeeksPerSec', 'SqlElapsedUs', 'TestMaxDop', 'ForcedParallelPlan',
    'Sessions', 'ScalingEfficiencyPct', 'DataSizeMB', 'CompressionRatio', 'NumericSortMs', 'StringSortMs',
    'MultiKeySortMs', 'SeekIterations', 'ClusteredSeekMs', 'NonClusteredSeekMs', 'RangeScanMs', 'FullScanMs'
)

#region Helper Functions

function Write-BenchmarkLog {
    param([string]$Message, [string]$Level = "INFO")
    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $color = switch ($Level) {
        "INFO"    { "Cyan" }
        "SUCCESS" { "Green" }
        "WARNING" { "Yellow" }
        "ERROR"   { "Red" }
        default   { "White" }
    }
    Write-Host "[$timestamp] [$Level] $Message" -ForegroundColor $color
}

function ConvertFrom-DbValue {
    # Converts DBNull (returned by Invoke-Sqlcmd for SQL NULL) to $null.
    param($Value)
    if ($null -eq $Value -or $Value -is [System.DBNull]) { return $null }
    return $Value
}

function Initialize-SqlModule {
    # Makes Invoke-Sqlcmd available: SqlServer module first, SQLPS as fallback.
    if (-not (Get-Command -Name Invoke-Sqlcmd -ErrorAction SilentlyContinue)) {
        if (Get-Module -ListAvailable -Name SqlServer) {
            Import-Module SqlServer -ErrorAction Stop
        }
        elseif (Get-Module -ListAvailable -Name SQLPS) {
            # SQLPS changes the current location to SQLSERVER:\ on import.
            Push-Location
            try {
                Import-Module SQLPS -DisableNameChecking -ErrorAction Stop
            }
            finally {
                Pop-Location
            }
        }
    }

    $cmd = Get-Command -Name Invoke-Sqlcmd -ErrorAction SilentlyContinue
    if (-not $cmd) {
        Write-BenchmarkLog "Neither the SqlServer nor the SQLPS module is available. Install it with: Install-Module SqlServer -Scope CurrentUser" -Level "ERROR"
        exit 1
    }
    $moduleInfo = if ($cmd.Module) { "$($cmd.Module.Name) $($cmd.Module.Version)" } else { "unknown module" }
    Write-BenchmarkLog "Using Invoke-Sqlcmd from $moduleInfo"
}

function Initialize-SqlConnection {
    # Builds the Invoke-Sqlcmd parameter set once, passing only parameters the loaded version supports.
    $supported = (Get-Command -Name Invoke-Sqlcmd).Parameters

    $params = @{
        ServerInstance = $ServerInstance
        Database       = $Database
    }
    if ($QueryTimeout -gt 0) {
        $params.QueryTimeout = $QueryTimeout
    }
    if ($TrustServerCertificate) {
        if ($supported.ContainsKey('TrustServerCertificate')) {
            $params.TrustServerCertificate = $true
        }
        else {
            Write-BenchmarkLog "-TrustServerCertificate is not supported by the loaded Invoke-Sqlcmd and is ignored" -Level "WARNING"
        }
    }
    if ($supported.ContainsKey('ApplicationName')) {
        $params.ApplicationName = 'SqlCpuBenchmark'
    }
    if ($Credential -ne [System.Management.Automation.PSCredential]::Empty) {
        if ($supported.ContainsKey('Credential')) {
            $params.Credential = $Credential
        }
        elseif ($supported.ContainsKey('Username') -and $supported.ContainsKey('Password')) {
            $params.Username = $Credential.UserName
            $params.Password = $Credential.GetNetworkCredential().Password
        }
        else {
            Write-BenchmarkLog "The loaded Invoke-Sqlcmd supports neither -Credential nor -Username/-Password" -Level "ERROR"
            exit 1
        }
    }
    $script:SqlBaseParams = $params
}

function Invoke-SqlQuery {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Query,
        [switch]$NoErrorLog
    )
    $params = $script:SqlBaseParams.Clone()
    try {
        Invoke-Sqlcmd @params -Query $Query -ErrorAction Stop
    }
    catch {
        if (-not $NoErrorLog) {
            Write-BenchmarkLog "SQL Error: $($_.Exception.Message)" -Level "ERROR"
        }
        throw
    }
}

#endregion

#region Workload Configuration

function Resolve-WorkloadSize {
    # Handles the deprecated -DurationSeconds parameter (it never controlled the run time).
    if ($script:BoundParams.ContainsKey('DurationSeconds')) {
        if ($script:BoundParams.ContainsKey('WorkloadSize')) {
            Write-BenchmarkLog "-DurationSeconds is deprecated (it never controlled the run time) and is ignored because -WorkloadSize was specified" -Level "WARNING"
            return $WorkloadSize
        }
        $mapped = if ($DurationSeconds -le 30) { 'Small' } elseif ($DurationSeconds -le 120) { 'Medium' } else { 'Large' }
        Write-BenchmarkLog "-DurationSeconds is deprecated (it never controlled the run time). Mapped -DurationSeconds $DurationSeconds to -WorkloadSize $mapped; use -WorkloadSize instead" -Level "WARNING"
        return $mapped
    }
    return $WorkloadSize
}

function Get-WorkloadProfile {
    # Fixed, hardware-independent workload sizes so every server processes identical data.
    param(
        [ValidateSet('Small', 'Medium', 'Large')]
        [string]$Size
    )
    # Loop iterations and in-batch passes set the run time; the table sizes (tempdb/buffer pool) stay moderate.
    $profiles = @{
        Small  = @{
            IntegerIterations = 2800000;  FloatIterations = 2100000;  StringIterations = 700000
            HashRows = 1000000;           ParallelRows = 2000000
            CompressionKB = 2048;         CompressionPasses = 40
            MemoryRows = 400000;          MemoryPasses = 25
            SortRows = 100000
            IndexRows = 200000;           SeekIterations = 10000
            ConcurrencyIterations = 200000
        }
        Medium = @{
            IntegerIterations = 14000000; FloatIterations = 10500000; StringIterations = 3500000
            HashRows = 5000000;           ParallelRows = 10000000
            CompressionKB = 8192;         CompressionPasses = 40
            MemoryRows = 2000000;         MemoryPasses = 25
            SortRows = 500000
            IndexRows = 1000000;          SeekIterations = 50000
            ConcurrencyIterations = 1000000
        }
        Large  = @{
            IntegerIterations = 70000000; FloatIterations = 52500000; StringIterations = 17500000
            HashRows = 20000000;          ParallelRows = 40000000
            CompressionKB = 32768;        CompressionPasses = 40
            MemoryRows = 8000000;         MemoryPasses = 25
            SortRows = 2000000
            IndexRows = 4000000;          SeekIterations = 200000
            ConcurrencyIterations = 4000000
        }
    }
    return $profiles[$Size]
}

function Get-TallySql {
    # Stacked-CTE numbers source (16^8 rows capacity). No system tables, works on SQL Server 2016+.
    # The caller declares the row count variable and references the CTE as Tally(n).
    param([string]$RowCountVariable = '@rows')
    return @"
;WITH L0 AS (SELECT c FROM (VALUES (1),(1),(1),(1),(1),(1),(1),(1),(1),(1),(1),(1),(1),(1),(1),(1)) AS v(c)),
L1 AS (SELECT 1 AS c FROM L0 AS a CROSS JOIN L0 AS b),
L2 AS (SELECT 1 AS c FROM L1 AS a CROSS JOIN L1 AS b),
L3 AS (SELECT 1 AS c FROM L2 AS a CROSS JOIN L2 AS b),
Tally AS (SELECT TOP ($RowCountVariable) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS n FROM L3)
"@
}

#endregion

#region Data Collection Functions

function Test-SqlServerVersion {
    # First query of the run: verifies connectivity and the minimum version (2016 SP2 = 13.0.5026).
    try {
        $row = Invoke-SqlQuery -Query "SELECT CAST(SERVERPROPERTY('ProductVersion') AS NVARCHAR(128)) AS ProductVersion, CAST(SERVERPROPERTY('EngineEdition') AS INT) AS EngineEdition;" -NoErrorLog
    }
    catch {
        Write-BenchmarkLog "Could not connect to ${ServerInstance}: $($_.Exception.Message)" -Level "ERROR"
        Write-BenchmarkLog "Hint: the SqlServer module v22+ defaults to Encrypt=Mandatory. If the server uses a self-signed certificate, add -TrustServerCertificate. Use -Credential for SQL authentication." -Level "WARNING"
        exit 1
    }

    $versionText = [string](ConvertFrom-DbValue $row.ProductVersion)
    $engineEdition = ConvertFrom-DbValue $row.EngineEdition
    $version = $null
    if (-not [System.Version]::TryParse($versionText, [ref]$version)) {
        Write-BenchmarkLog "Could not parse SQL Server version '$versionText'" -Level "ERROR"
        exit 1
    }
    # EngineEdition 8 = Azure SQL Managed Instance (reports 12.0 but supports every feature used here).
    $supported = ($version.Major -gt 13) -or ($version.Major -eq 13 -and $version.Build -ge 5026) -or ($engineEdition -eq 8)
    if (-not $supported) {
        Write-BenchmarkLog "SQL Server 2016 SP2 (13.0.5026) or later is required (found $versionText)" -Level "ERROR"
        exit 1
    }
    return $version
}

function Get-SqlServerInfo {
    param([System.Version]$Version)

    Write-BenchmarkLog "Collecting SQL Server information..."

    $sqlInfo = Invoke-SqlQuery -Query @"
        SELECT
            CAST(ISNULL(SERVERPROPERTY('ServerName'), @@SERVERNAME) AS NVARCHAR(256)) AS ServerName,
            CAST(SERVERPROPERTY('MachineName') AS NVARCHAR(256)) AS MachineName,
            CAST(SERVERPROPERTY('ComputerNamePhysicalNetBIOS') AS NVARCHAR(256)) AS PhysicalHostName,
            CAST(SERVERPROPERTY('ProductVersion') AS NVARCHAR(128)) AS ProductVersion,
            CAST(SERVERPROPERTY('ProductLevel') AS NVARCHAR(128)) AS ProductLevel,
            CAST(SERVERPROPERTY('ProductUpdateLevel') AS NVARCHAR(128)) AS ProductUpdateLevel,
            CAST(SERVERPROPERTY('Edition') AS NVARCHAR(128)) AS Edition,
            CAST(SERVERPROPERTY('EngineEdition') AS INT) AS EngineEdition,
            CAST(SERVERPROPERTY('Collation') AS NVARCHAR(128)) AS Collation,
            CAST(SERVERPROPERTY('IsHadrEnabled') AS INT) AS IsHadrEnabled,
            CAST(SERVERPROPERTY('IsClustered') AS INT) AS IsClustered,
            @@VERSION AS FullVersion,
            (SELECT CAST(value_in_use AS INT) FROM sys.configurations WHERE name = N'max degree of parallelism') AS MAXDOP,
            (SELECT CAST(value_in_use AS INT) FROM sys.configurations WHERE name = N'cost threshold for parallelism') AS CostThreshold,
            (SELECT wg.max_dop
             FROM sys.dm_exec_sessions AS s
             JOIN sys.dm_resource_governor_workload_groups AS wg ON wg.group_id = s.group_id
             WHERE s.session_id = @@SPID) AS ResourceGovernorMaxDop;
"@

    $hostPlatform = 'Windows'
    if ($Version.Major -ge 14) {
        try {
            $hostRow = Invoke-SqlQuery -Query "SELECT TOP (1) host_platform FROM sys.dm_os_host_info;"
            $value = ConvertFrom-DbValue $hostRow.host_platform
            if ($value) { $hostPlatform = [string]$value }
        }
        catch {
            Write-BenchmarkLog "Could not read sys.dm_os_host_info; assuming a Windows host" -Level "WARNING"
        }
    }

    $levelText = ConvertFrom-DbValue $sqlInfo.ProductLevel
    $updateLevel = ConvertFrom-DbValue $sqlInfo.ProductUpdateLevel
    if ($updateLevel) { $levelText = "$levelText-$updateLevel" }

    return @{
        ServerName             = ConvertFrom-DbValue $sqlInfo.ServerName
        MachineName            = ConvertFrom-DbValue $sqlInfo.MachineName
        PhysicalHostName       = ConvertFrom-DbValue $sqlInfo.PhysicalHostName
        ProductVersion         = ConvertFrom-DbValue $sqlInfo.ProductVersion
        ProductLevel           = $levelText
        Edition                = ConvertFrom-DbValue $sqlInfo.Edition
        EngineEdition          = ConvertFrom-DbValue $sqlInfo.EngineEdition
        SqlMajorVersion        = $Version.Major
        Collation              = ConvertFrom-DbValue $sqlInfo.Collation
        IsHadrEnabled          = ConvertFrom-DbValue $sqlInfo.IsHadrEnabled
        IsClustered            = ConvertFrom-DbValue $sqlInfo.IsClustered
        FullVersion            = ConvertFrom-DbValue $sqlInfo.FullVersion
        MAXDOP                 = ConvertFrom-DbValue $sqlInfo.MAXDOP
        CostThreshold          = ConvertFrom-DbValue $sqlInfo.CostThreshold
        ResourceGovernorMaxDop = ConvertFrom-DbValue $sqlInfo.ResourceGovernorMaxDop
        HostPlatform           = $hostPlatform
    }
}

function Test-IsLocalSqlHost {
    # The benchmark runs on the SQL Server host when the physical NetBIOS name matches this computer.
    param([string]$PhysicalHostName)
    if ([string]::IsNullOrWhiteSpace($PhysicalHostName)) { return $false }

    $clientName = $env:COMPUTERNAME
    if ([string]::IsNullOrWhiteSpace($clientName)) { $clientName = [System.Environment]::MachineName }
    if ([string]::IsNullOrWhiteSpace($clientName)) { return $false }

    $hostShort = ($PhysicalHostName -split '\.')[0]
    $clientShort = ($clientName -split '\.')[0]
    if ($hostShort -eq $clientShort) { return $true }
    # NetBIOS names are truncated to 15 characters.
    if ($hostShort.Length -eq 15 -and $clientShort.Length -gt 15 -and $clientShort.Substring(0, 15) -eq $hostShort) { return $true }
    return $false
}

function Get-CimHardwareDetail {
    # Reads Win32_Processor and the active power plan, locally or through a CIM session.
    param($CimSession)

    $cimParams = @{ ErrorAction = 'Stop' }
    if ($CimSession) { $cimParams.CimSession = $CimSession }

    $cpus = @(Get-CimInstance -ClassName Win32_Processor @cimParams)
    $detail = @{
        CpuModel             = (($cpus | Select-Object -First 1).Name -replace '\s+', ' ').Trim()
        CpuCores             = ($cpus | Measure-Object -Property NumberOfCores -Sum).Sum
        CpuLogicalProcessors = ($cpus | Measure-Object -Property NumberOfLogicalProcessors -Sum).Sum
        CpuClockSpeedMHz     = ($cpus | Select-Object -First 1).MaxClockSpeed
        PowerPlan            = 'Unknown'
    }
    try {
        $plan = Get-CimInstance -Namespace 'root\cimv2\power' -ClassName Win32_PowerPlan -Filter "IsActive = True" @cimParams |
            Select-Object -First 1
        if ($plan) { $detail.PowerPlan = $plan.ElementName }
    }
    catch {
        Write-BenchmarkLog "Could not read the active power plan: $($_.Exception.Message)" -Level "WARNING"
    }
    return $detail
}

function Get-HostHardwareInfo {
    # CPU model/clock/power plan of the SQL Server HOST (not the client running this script).
    param(
        [string]$PhysicalHostName,
        [bool]$IsLocalHost,
        [string]$HostPlatform
    )

    $info = @{
        CpuModel             = 'Unknown'
        CpuCores             = $null
        CpuLogicalProcessors = $null
        CpuClockSpeedMHz     = $null
        PowerPlan            = 'Unknown'
        Source               = 'SqlOnly'
    }
    $reason = $null
    $clientIsWindows = [System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT

    if ($IsLocalHost) {
        if ($clientIsWindows -and (Get-Command -Name Get-CimInstance -ErrorAction SilentlyContinue)) {
            try {
                $detail = Get-CimHardwareDetail
                foreach ($key in $detail.Keys) { $info[$key] = $detail[$key] }
                $info.Source = 'LocalCIM'
            }
            catch {
                $reason = "local CIM query failed: $($_.Exception.Message)"
            }
        }
        elseif (Test-Path -LiteralPath '/proc/cpuinfo') {
            try {
                $lines = Get-Content -LiteralPath '/proc/cpuinfo' -ErrorAction Stop
                $modelLine = $lines | Where-Object { $_ -match '^model name\s*:' } | Select-Object -First 1
                $mhzLine = $lines | Where-Object { $_ -match '^cpu MHz\s*:' } | Select-Object -First 1
                if ($modelLine) {
                    $info.CpuModel = (($modelLine -split ':', 2)[1]).Trim()
                    $info.Source = 'ProcCpuinfo'
                }
                if ($mhzLine) {
                    $mhz = 0.0
                    if ([double]::TryParse((($mhzLine -split ':', 2)[1]).Trim(), [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$mhz)) {
                        $info.CpuClockSpeedMHz = [int][Math]::Round($mhz)
                    }
                }
                if (-not $modelLine) { $reason = "/proc/cpuinfo has no 'model name' field" }
            }
            catch {
                $reason = "could not read /proc/cpuinfo: $($_.Exception.Message)"
            }
        }
        else {
            $reason = "no CIM or /proc/cpuinfo available on this client"
        }
    }
    elseif ($HostPlatform -ne 'Windows') {
        $reason = "SQL Server runs on a remote $HostPlatform host"
    }
    else {
        # Remote Windows host: CIM over WSMan, then DCOM.
        if (Get-Command -Name New-CimSession -ErrorAction SilentlyContinue) {
            $session = $null
            try {
                try {
                    $session = New-CimSession -ComputerName $PhysicalHostName -OperationTimeoutSec 15 -ErrorAction Stop
                }
                catch {
                    $dcom = New-CimSessionOption -Protocol Dcom
                    $session = New-CimSession -ComputerName $PhysicalHostName -SessionOption $dcom -OperationTimeoutSec 15 -ErrorAction Stop
                }
                $detail = Get-CimHardwareDetail -CimSession $session
                foreach ($key in $detail.Keys) { $info[$key] = $detail[$key] }
                $info.Source = 'RemoteCIM'
            }
            catch {
                $reason = "remote CIM to $PhysicalHostName failed: $($_.Exception.Message)"
            }
            finally {
                if ($session) { Remove-CimSession -CimSession $session -ErrorAction SilentlyContinue }
            }
        }
        else {
            $reason = "CIM cmdlets are not available on this client"
        }

        if ($info.Source -eq 'SqlOnly') {
            # Fallback: read the CPU name and clock from the host registry through SQL Server.
            try {
                $reg = Invoke-SqlQuery -NoErrorLog -Query @"
                    SET NOCOUNT ON;
                    DECLARE @name NVARCHAR(512), @mhz INT;
                    BEGIN TRY
                        EXEC master.dbo.xp_instance_regread N'HKEY_LOCAL_MACHINE', N'HARDWARE\DESCRIPTION\System\CentralProcessor\0', N'ProcessorNameString', @name OUTPUT;
                        EXEC master.dbo.xp_instance_regread N'HKEY_LOCAL_MACHINE', N'HARDWARE\DESCRIPTION\System\CentralProcessor\0', N'~MHz', @mhz OUTPUT;
                    END TRY
                    BEGIN CATCH
                        SET @name = NULL;
                    END CATCH;
                    SELECT @name AS ProcessorName, @mhz AS ClockMHz;
"@
                $name = ConvertFrom-DbValue $reg.ProcessorName
                if ($name) {
                    $info.CpuModel = ([string]$name -replace '\s+', ' ').Trim()
                    $info.CpuClockSpeedMHz = ConvertFrom-DbValue $reg.ClockMHz
                    $info.Source = 'Registry'
                }
                else {
                    $reason = "$reason; xp_instance_regread returned no data (missing permission?)"
                }
            }
            catch {
                $reason = "$reason; xp_instance_regread failed: $($_.Exception.Message)"
            }
        }
    }

    if ($info.Source -eq 'SqlOnly' -or $info.CpuModel -eq 'Unknown') {
        Write-BenchmarkLog "CPU model/clock speed of the SQL Server host could not be determined ($reason); recorded as Unknown. Core counts come from SQL Server DMVs." -Level "WARNING"
    }
    return $info
}

function Get-Ec2InstanceType {
    # -EC2InstanceType wins. IMDS (169.254.169.254) is only meaningful on the SQL Server host itself.
    param([bool]$IsLocalHost)

    if (-not [string]::IsNullOrWhiteSpace($EC2InstanceType)) { return $EC2InstanceType.Trim() }
    if (-not $IsLocalHost) {
        Write-BenchmarkLog "EC2 instance type cannot be detected for a remote target; pass -EC2InstanceType to record it"
        return 'Unknown'
    }

    $instanceType = 'N/A'
    try {
        # IMDSv2 (token-based) first
        $token = Invoke-RestMethod -Uri "http://169.254.169.254/latest/api/token" -Method PUT -Headers @{ "X-aws-ec2-metadata-token-ttl-seconds" = "21600" } -TimeoutSec 2 -ErrorAction Stop
        $instanceType = Invoke-RestMethod -Uri "http://169.254.169.254/latest/meta-data/instance-type" -Headers @{ "X-aws-ec2-metadata-token" = $token } -TimeoutSec 2 -ErrorAction Stop
    }
    catch {
        try {
            # Fallback to IMDSv1
            $instanceType = Invoke-RestMethod -Uri "http://169.254.169.254/latest/meta-data/instance-type" -TimeoutSec 2 -ErrorAction Stop
        }
        catch {
            # Not running on EC2 or IMDS disabled
            $instanceType = 'N/A'
        }
    }
    return [string]$instanceType
}

function Get-ServerHardwareInfo {
    param([hashtable]$SqlInfo)

    Write-BenchmarkLog "Collecting hardware information..."

    # Core/socket topology from SQL Server (socket_count/cores_per_socket need 2016 SP2+).
    $cpuInfo = Invoke-SqlQuery -Query @"
        SELECT
            cpu_count AS LogicalCPUs,
            hyperthread_ratio AS HyperthreadRatio,
            socket_count AS Sockets,
            cores_per_socket AS CoresPerSocket,
            socket_count * cores_per_socket AS PhysicalCores,
            numa_node_count AS NumaNodes,
            scheduler_count AS SchedulerCount,
            max_workers_count AS MaxWorkers,
            physical_memory_kb / 1024 AS PhysicalMemoryMB,
            committed_kb / 1024 AS CommittedMemoryMB,
            committed_target_kb / 1024 AS TargetMemoryMB,
            virtual_machine_type_desc AS VirtualMachineType
        FROM sys.dm_os_sys_info;
"@

    $logicalCpus = [int](ConvertFrom-DbValue $cpuInfo.LogicalCPUs)
    $physicalCores = ConvertFrom-DbValue $cpuInfo.PhysicalCores
    if ($null -eq $physicalCores -or [int]$physicalCores -le 0) {
        Write-BenchmarkLog "sys.dm_os_sys_info did not report socket_count/cores_per_socket; using the logical CPU count as physical cores" -Level "WARNING"
        $physicalCores = $logicalCpus
    }
    $physicalCores = [int]$physicalCores

    $isLocal = Test-IsLocalSqlHost -PhysicalHostName $SqlInfo.PhysicalHostName
    Write-BenchmarkLog ("SQL Server host {0} is {1}" -f $SqlInfo.PhysicalHostName, $(if ($isLocal) { 'this computer (local hardware detection)' } else { "a remote $($SqlInfo.HostPlatform) host" }))

    $hostInfo = Get-HostHardwareInfo -PhysicalHostName $SqlInfo.PhysicalHostName -IsLocalHost $isLocal -HostPlatform $SqlInfo.HostPlatform
    $ec2Type = Get-Ec2InstanceType -IsLocalHost $isLocal

    # SMT from host data when available, else from SQL (logical CPUs > physical cores).
    if ($hostInfo.CpuCores -and $hostInfo.CpuLogicalProcessors) {
        $smtEnabled = [int]$hostInfo.CpuLogicalProcessors -gt [int]$hostInfo.CpuCores
    }
    else {
        $smtEnabled = $logicalCpus -gt $physicalCores
    }

    return @{
        ServerName             = $SqlInfo.ServerName
        MachineName            = $SqlInfo.MachineName
        PhysicalHostName       = $SqlInfo.PhysicalHostName
        IsLocalHost            = $isLocal
        HostPlatform           = $SqlInfo.HostPlatform
        HardwareInfoSource     = $hostInfo.Source
        EC2InstanceType        = $ec2Type
        CpuModel               = $hostInfo.CpuModel
        CpuCores               = $hostInfo.CpuCores
        CpuClockSpeedMHz       = $hostInfo.CpuClockSpeedMHz
        SmtEnabled             = $smtEnabled
        LogicalCPUs            = $logicalCpus
        PhysicalCores          = $physicalCores
        HyperthreadRatio       = ConvertFrom-DbValue $cpuInfo.HyperthreadRatio
        Sockets                = ConvertFrom-DbValue $cpuInfo.Sockets
        CoresPerSocket         = ConvertFrom-DbValue $cpuInfo.CoresPerSocket
        NumaNodes              = ConvertFrom-DbValue $cpuInfo.NumaNodes
        SchedulerCount         = ConvertFrom-DbValue $cpuInfo.SchedulerCount
        MaxWorkers             = ConvertFrom-DbValue $cpuInfo.MaxWorkers
        PhysicalMemoryMB       = ConvertFrom-DbValue $cpuInfo.PhysicalMemoryMB
        CommittedMemoryMB      = ConvertFrom-DbValue $cpuInfo.CommittedMemoryMB
        TargetMemoryMB         = ConvertFrom-DbValue $cpuInfo.TargetMemoryMB
        MAXDOP                 = $SqlInfo.MAXDOP
        CostThreshold          = $SqlInfo.CostThreshold
        PowerPlan              = $hostInfo.PowerPlan
        VirtualMachineType     = ConvertFrom-DbValue $cpuInfo.VirtualMachineType
        ResourceGovernorMaxDop = $SqlInfo.ResourceGovernorMaxDop
        PreRunSqlCpuPct        = $null
        PreRunSystemIdlePct    = $null
        PreRunActiveRequests   = $null
    }
}

function Get-PreRunActivity {
    # Latest scheduler-monitor sample (written about once a minute) plus other active user requests.
    # SQL Server on Linux always reports SystemIdle = 0, so it is recorded as unknown there.
    param([string]$HostPlatform)
    $row = Invoke-SqlQuery -Query @"
        SET NOCOUNT ON;
        DECLARE @sqlCpu INT, @idle INT, @active INT;
        SELECT TOP (1)
            @sqlCpu = x.record.value('(./Record/SchedulerMonitorEvent/SystemHealth/ProcessUtilization)[1]', 'int'),
            @idle = x.record.value('(./Record/SchedulerMonitorEvent/SystemHealth/SystemIdle)[1]', 'int')
        FROM (
            SELECT [timestamp], CONVERT(xml, record) AS record
            FROM sys.dm_os_ring_buffers
            WHERE ring_buffer_type = N'RING_BUFFER_SCHEDULER_MONITOR'
              AND record LIKE N'%<SystemHealth>%'
        ) AS x
        ORDER BY x.[timestamp] DESC;

        SELECT @active = COUNT(*)
        FROM sys.dm_exec_requests AS r
        JOIN sys.dm_exec_sessions AS s ON s.session_id = r.session_id
        WHERE s.is_user_process = 1
          AND r.session_id <> @@SPID;

        SELECT @sqlCpu AS SqlCpuPct, @idle AS SystemIdlePct, @active AS ActiveRequests;
"@
    $idle = ConvertFrom-DbValue $row.SystemIdlePct
    if ($HostPlatform -and $HostPlatform -ne 'Windows') { $idle = $null }
    return @{
        PreRunSqlCpuPct      = ConvertFrom-DbValue $row.SqlCpuPct
        PreRunSystemIdlePct  = $idle
        PreRunActiveRequests = ConvertFrom-DbValue $row.ActiveRequests
    }
}

#endregion

#region Result Helpers

function Initialize-BenchmarkResult {
    # Creates a result with every per-test CSV column present (unset values stay $null).
    param(
        [string]$TestName,
        [string]$MetricName,
        [string]$MetricUnit,
        [bool]$HigherIsBetter = $true
    )
    $result = @{}
    foreach ($column in $script:ResultColumns) { $result[$column] = $null }
    $result.TestName = $TestName
    $result.MetricName = $MetricName
    $result.MetricUnit = $MetricUnit
    $result.HigherIsBetter = $HigherIsBetter
    $result.Status = 'Success'
    return $result
}

function Get-SafeRate {
    # Amount per second; $null instead of a divide-by-zero when the elapsed time is 0.
    param($Amount, $ElapsedUs)
    if ($null -eq $Amount -or $null -eq $ElapsedUs) { return $null }
    $elapsed = [double]$ElapsedUs
    if ($elapsed -le 0) { return $null }
    return [Math]::Round([double]$Amount / ($elapsed / 1000000.0), 2)
}

function Measure-RepeatStatistics {
    # Median, min, max and coefficient of variation (sample standard deviation / mean) of the repetitions.
    param([object[]]$Values)

    $clean = @($Values | Where-Object { $null -ne $_ } | ForEach-Object { [double]$_ } | Sort-Object)
    $count = $clean.Count
    if ($count -eq 0) { return $null }

    $middle = [int][Math]::Floor($count / 2)
    if ($count % 2 -eq 1) {
        $median = $clean[$middle]
    }
    else {
        $median = ($clean[$middle - 1] + $clean[$middle]) / 2.0
    }

    $mean = ($clean | Measure-Object -Average).Average
    $cv = 0.0
    if ($count -gt 1 -and $mean -ne 0) {
        $sumSq = 0.0
        foreach ($v in $clean) { $sumSq += ($v - $mean) * ($v - $mean) }
        $cv = 100.0 * [Math]::Sqrt($sumSq / ($count - 1)) / $mean
    }

    return @{
        Median = $median
        Min    = $clean[0]
        Max    = $clean[$count - 1]
        CVPct  = $cv
        Count  = $count
    }
}

function Get-MedianValue {
    param([object[]]$Values)
    $stats = Measure-RepeatStatistics -Values $Values
    if ($null -eq $stats) { return $null }
    return $stats.Median
}

function Complete-BenchmarkResult {
    # Fills the metric columns from the per-repetition values; marks the result Failed when no valid repetition exists.
    param(
        [hashtable]$Result,
        [object[]]$RepMetricValues,
        [object[]]$RepElapsedUs
    )

    $stats = Measure-RepeatStatistics -Values $RepMetricValues
    $elapsedMedian = Get-MedianValue -Values $RepElapsedUs
    if ($null -ne $elapsedMedian) {
        $Result.SqlElapsedUs = [long][Math]::Round($elapsedMedian)
        $Result.SqlElapsedMs = [Math]::Round($elapsedMedian / 1000.0, 3)
    }

    if ($null -eq $stats) {
        $Result.Status = 'Failed'
        $Result.ErrorMessage = 'Elapsed time was zero or no data returned; use a larger -WorkloadSize'
        return
    }

    $Result.MetricValue = [Math]::Round($stats.Median, 2)
    $Result.MetricMin = [Math]::Round($stats.Min, 2)
    $Result.MetricMax = [Math]::Round($stats.Max, 2)
    $Result.MetricCVPct = [Math]::Round($stats.CVPct, 2)
    if (@('IterationsPerSec', 'RowsPerSec', 'ThroughputMBps', 'SeeksPerSec') -contains $Result.MetricName) {
        $Result[$Result.MetricName] = $Result.MetricValue
    }
}

function Invoke-BenchmarkTest {
    # Runs one test (or a group such as the MAXDOP series) and converts any error into Failed rows.
    param(
        [string]$TestName,
        [string]$MetricName,
        [string]$MetricUnit,
        [bool]$HigherIsBetter = $true,
        [string[]]$ExpectedTestNames,
        [scriptblock]$ScriptBlock
    )

    try {
        return @(& $ScriptBlock)
    }
    catch {
        $failureMessage = ($_.Exception.Message -replace '[\r\n]+', ' ').Trim()
        Write-BenchmarkLog "$TestName failed: $failureMessage" -Level "ERROR"
        $failedNames = if ($ExpectedTestNames) { $ExpectedTestNames } else { @($TestName) }
        $failedResults = foreach ($failedName in $failedNames) {
            $failedResult = Initialize-BenchmarkResult -TestName $failedName -MetricName $MetricName -MetricUnit $MetricUnit -HigherIsBetter $HigherIsBetter
            $failedResult.Status = 'Failed'
            $failedResult.ErrorMessage = $failureMessage
            $failedResult
        }
        return @($failedResults)
    }
}

#endregion

#region Benchmark Functions

function Get-IntegerLoopSql {
    # Integer CPU loop (also used per session by the concurrency test). Times each repetition in microseconds.
    param([long]$Iterations, [int]$Repeat)
    return @"
        SET NOCOUNT ON;
        DECLARE @iterations BIGINT = $Iterations, @repeat INT = $Repeat, @rep INT = 1;
        DECLARE @i BIGINT, @result BIGINT, @start DATETIME2(7), @end DATETIME2(7);
        DECLARE @runs TABLE (RepNo INT NOT NULL, ElapsedUs BIGINT NOT NULL, Iterations BIGINT NOT NULL,
                             CheckSum BIGINT NULL, StartUtc DATETIME2(7) NOT NULL, EndUtc DATETIME2(7) NOT NULL);

        WHILE @rep <= @repeat
        BEGIN
            SET @i = 0;
            SET @result = 0;
            SET @start = SYSUTCDATETIME();

            WHILE @i < @iterations
            BEGIN
                SET @result = @result + (@i * 17) % 1000000007;
                SET @result = @result - (@i / 3);
                SET @result = @result ^ (@i & 0xFFFF);
                SET @i = @i + 1;
            END

            SET @end = SYSUTCDATETIME();
            INSERT INTO @runs (RepNo, ElapsedUs, Iterations, CheckSum, StartUtc, EndUtc)
            VALUES (@rep, DATEDIFF_BIG(MICROSECOND, @start, @end), @i, @result, @start, @end);
            SET @rep = @rep + 1;
        END

        SELECT RepNo, ElapsedUs, Iterations, CheckSum, StartUtc, EndUtc FROM @runs ORDER BY RepNo;
"@
}

function Complete-LoopResult {
    # Shared post-processing for the WHILE-loop tests (rate = iterations executed / elapsed).
    param([hashtable]$Result, [object[]]$Rows, [long]$ClientElapsedMs)

    $rates = New-Object System.Collections.Generic.List[object]
    $elapsed = New-Object System.Collections.Generic.List[object]
    foreach ($row in $Rows) {
        $us = ConvertFrom-DbValue $row.ElapsedUs
        $iterationsDone = ConvertFrom-DbValue $row.Iterations
        $rates.Add((Get-SafeRate -Amount $iterationsDone -ElapsedUs $us))
        $elapsed.Add($us)
        $Result.Iterations = $iterationsDone
    }
    $Result.ClientElapsedMs = $ClientElapsedMs
    Complete-BenchmarkResult -Result $Result -RepMetricValues $rates.ToArray() -RepElapsedUs $elapsed.ToArray()
    return $Result
}

function Invoke-CpuIntegerBenchmark {
    param([long]$Iterations, [int]$Repeat, [string]$TestName = "CPU_Integer_SingleThread")

    Write-BenchmarkLog "Running $TestName benchmark ($Iterations iterations x $Repeat)..."
    $result = Initialize-BenchmarkResult -TestName $TestName -MetricName 'IterationsPerSec' -MetricUnit 'iter/sec'

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $rows = @(Invoke-SqlQuery -Query (Get-IntegerLoopSql -Iterations $Iterations -Repeat $Repeat))
    $stopwatch.Stop()

    return Complete-LoopResult -Result $result -Rows $rows -ClientElapsedMs $stopwatch.ElapsedMilliseconds
}

function Invoke-CpuFloatBenchmark {
    param([long]$Iterations, [int]$Repeat, [string]$TestName = "CPU_Float_SingleThread")

    Write-BenchmarkLog "Running $TestName benchmark ($Iterations iterations x $Repeat)..."
    $result = Initialize-BenchmarkResult -TestName $TestName -MetricName 'IterationsPerSec' -MetricUnit 'iter/sec'

    $query = @"
        SET NOCOUNT ON;
        DECLARE @iterations BIGINT = $Iterations, @repeat INT = $Repeat, @rep INT = 1;
        DECLARE @i BIGINT, @result FLOAT, @start DATETIME2(7), @end DATETIME2(7);
        DECLARE @runs TABLE (RepNo INT NOT NULL, ElapsedUs BIGINT NOT NULL, Iterations BIGINT NOT NULL, CheckSum FLOAT NULL);

        WHILE @rep <= @repeat
        BEGIN
            SET @i = 0;
            SET @result = 0.0;
            SET @start = SYSUTCDATETIME();

            WHILE @i < @iterations
            BEGIN
                SET @result = @result + SIN(CAST(@i AS FLOAT) * 0.001);
                SET @result = @result + COS(CAST(@i AS FLOAT) * 0.001);
                SET @result = @result + SQRT(CAST(@i AS FLOAT) + 1.0);
                SET @i = @i + 1;
            END

            SET @end = SYSUTCDATETIME();
            INSERT INTO @runs (RepNo, ElapsedUs, Iterations, CheckSum)
            VALUES (@rep, DATEDIFF_BIG(MICROSECOND, @start, @end), @i, @result);
            SET @rep = @rep + 1;
        END

        SELECT RepNo, ElapsedUs, Iterations, CheckSum FROM @runs ORDER BY RepNo;
"@

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $rows = @(Invoke-SqlQuery -Query $query)
    $stopwatch.Stop()

    return Complete-LoopResult -Result $result -Rows $rows -ClientElapsedMs $stopwatch.ElapsedMilliseconds
}

function Invoke-StringManipulationBenchmark {
    param([long]$Iterations, [int]$Repeat, [string]$TestName = "String_Manipulation")

    Write-BenchmarkLog "Running $TestName benchmark ($Iterations iterations x $Repeat)..."
    $result = Initialize-BenchmarkResult -TestName $TestName -MetricName 'IterationsPerSec' -MetricUnit 'iter/sec'

    $query = @"
        SET NOCOUNT ON;
        DECLARE @iterations INT = $Iterations, @repeat INT = $Repeat, @rep INT = 1;
        DECLARE @i INT, @result NVARCHAR(MAX), @len BIGINT, @start DATETIME2(7), @end DATETIME2(7);
        DECLARE @runs TABLE (RepNo INT NOT NULL, ElapsedUs BIGINT NOT NULL, Iterations BIGINT NOT NULL, TotalLength BIGINT NULL);

        WHILE @rep <= @repeat
        BEGIN
            SET @i = 0;
            SET @result = N'';
            SET @len = 0;
            SET @start = SYSUTCDATETIME();

            WHILE @i < @iterations
            BEGIN
                SET @result = CONCAT(
                    REPLICATE(N'X', @i % 10 + 1),
                    REVERSE(CAST(@i AS NVARCHAR(20))),
                    UPPER(SUBSTRING(N'abcdefghij', (@i % 10) + 1, 3))
                );
                SET @len = @len + LEN(@result);
                SET @i = @i + 1;
            END

            SET @end = SYSUTCDATETIME();
            INSERT INTO @runs (RepNo, ElapsedUs, Iterations, TotalLength)
            VALUES (@rep, DATEDIFF_BIG(MICROSECOND, @start, @end), @i, @len);
            SET @rep = @rep + 1;
        END

        SELECT RepNo, ElapsedUs, Iterations, TotalLength FROM @runs ORDER BY RepNo;
"@

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $rows = @(Invoke-SqlQuery -Query $query)
    $stopwatch.Stop()

    return Complete-LoopResult -Result $result -Rows $rows -ClientElapsedMs $stopwatch.ElapsedMilliseconds
}

function Invoke-HashAggregateBenchmark {
    param([long]$RowCount, [int]$Repeat, [string]$TestName = "Hash_Aggregate_MAXDOP1")

    Write-BenchmarkLog "Running $TestName benchmark ($RowCount rows x $Repeat)..."
    $result = Initialize-BenchmarkResult -TestName $TestName -MetricName 'RowsPerSec' -MetricUnit 'rows/sec'
    $result.TestMaxDop = 1

    # Data is materialized before the timer; only the hash aggregation is timed.
    $query = @"
        SET NOCOUNT ON;
        DECLARE @rows BIGINT = $RowCount, @repeat INT = $Repeat, @rep INT = 1;
        DECLARE @start DATETIME2(7), @grp BIGINT, @cnt BIGINT, @chk BIGINT;
        DECLARE @runs TABLE (RepNo INT NOT NULL, ElapsedUs BIGINT NOT NULL, ActualRows BIGINT NULL, GroupCount BIGINT NULL);

        CREATE TABLE #HashSource (n BIGINT NOT NULL);
        $(Get-TallySql)
        INSERT INTO #HashSource WITH (TABLOCK) (n)
        SELECT n FROM Tally;

        -- Warm scan so the data is in the buffer pool
        SELECT @cnt = COUNT_BIG(*) FROM #HashSource OPTION (MAXDOP 1);

        WHILE @rep <= @repeat
        BEGIN
            SET @start = SYSUTCDATETIME();

            SELECT @grp = COUNT_BIG(*),
                   @cnt = SUM(g.Cnt),
                   @chk = SUM(g.Total % 1000000007) + SUM(g.AvgVal) + SUM(CAST(g.ChkSum AS BIGINT))
            FROM (
                SELECT n % 1000 AS GroupKey,
                       COUNT_BIG(*) AS Cnt,
                       SUM(n) AS Total,
                       AVG(n) AS AvgVal,
                       CHECKSUM_AGG(CAST(n AS INT)) AS ChkSum
                FROM #HashSource
                GROUP BY n % 1000
            ) AS g
            OPTION (MAXDOP 1, HASH GROUP);

            INSERT INTO @runs (RepNo, ElapsedUs, ActualRows, GroupCount)
            VALUES (@rep, DATEDIFF_BIG(MICROSECOND, @start, SYSUTCDATETIME()), @cnt, @grp);
            SET @rep = @rep + 1;
        END

        DROP TABLE #HashSource;
        SELECT RepNo, ElapsedUs, ActualRows, GroupCount FROM @runs ORDER BY RepNo;
"@

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $rows = @(Invoke-SqlQuery -Query $query)
    $stopwatch.Stop()

    $rates = New-Object System.Collections.Generic.List[object]
    $elapsed = New-Object System.Collections.Generic.List[object]
    foreach ($row in $rows) {
        $us = ConvertFrom-DbValue $row.ElapsedUs
        $actualRows = ConvertFrom-DbValue $row.ActualRows
        $rates.Add((Get-SafeRate -Amount $actualRows -ElapsedUs $us))
        $elapsed.Add($us)
        $result.RowCount = $actualRows
    }
    $result.ClientElapsedMs = $stopwatch.ElapsedMilliseconds
    Complete-BenchmarkResult -Result $result -RepMetricValues $rates.ToArray() -RepElapsedUs $elapsed.ToArray()
    return $result
}

function Get-ParallelMaxDopList {
    # 1, 2, 4, 8, ... up to the physical core count, plus the core count itself when it is not a
    # power of two, plus 0 (all schedulers) when there are more logical CPUs than the largest value.
    param([int]$PhysicalCores, [int]$LogicalCPUs)

    $values = New-Object System.Collections.Generic.List[int]
    $values.Add(1)
    $dop = 2
    while ($dop -le $PhysicalCores) {
        $values.Add($dop)
        $dop = $dop * 2
    }
    if ($PhysicalCores -gt 1 -and -not $values.Contains($PhysicalCores)) {
        $values.Add($PhysicalCores)
    }
    $largest = ($values | Measure-Object -Maximum).Maximum
    if ($LogicalCPUs -gt $largest) {
        $values.Add(0)
    }
    return $values.ToArray()
}

function Test-ParallelPlanHint {
    # ENABLE_PARALLEL_PLAN_PREFERENCE (undocumented, 2016 SP1 CU2+) makes MAXDOP n > 1 produce a
    # parallel plan even when the query cost is below 'cost threshold for parallelism'.
    try {
        $null = Invoke-SqlQuery -NoErrorLog -Query "SELECT 1 AS x OPTION (USE HINT('ENABLE_PARALLEL_PLAN_PREFERENCE'));"
        return $true
    }
    catch {
        Write-BenchmarkLog "USE HINT('ENABLE_PARALLEL_PLAN_PREFERENCE') is not available; parallel plans depend on 'cost threshold for parallelism'" -Level "WARNING"
        return $false
    }
}

function Invoke-ParallelQueryBenchmark {
    param(
        [long]$RowCount,
        [int[]]$MaxDopList,
        [int]$Repeat,
        [bool]$ForceParallel,
        [string]$TestName = "Parallel_Query"
    )

    Write-BenchmarkLog "Running $TestName benchmark ($RowCount rows x $Repeat, MAXDOP $($MaxDopList -join ', '))..."

    # One block per MAXDOP value (the hint needs a literal). Only the aggregation is timed;
    # #Numbers is materialized once before any timer starts.
    $blocks = foreach ($dop in $MaxDopList) {
        $hint = "MAXDOP $dop"
        if ($ForceParallel -and $dop -ne 1) { $hint += ", USE HINT('ENABLE_PARALLEL_PLAN_PREFERENCE')" }
        @"
        SET @rep = 1;
        WHILE @rep <= @repeat
        BEGIN
            SET @start = SYSUTCDATETIME();

            SELECT @grp = COUNT_BIG(*),
                   @cnt = SUM(g.Cnt),
                   @chk = SUM(g.SumSquares % 1000000007) + SUM(g.AvgVal)
            FROM (
                SELECT n % 10000 AS GroupKey,
                       COUNT_BIG(*) AS Cnt,
                       SUM((n % 1000003) * (n % 1000003)) AS SumSquares,
                       AVG(n) AS AvgVal
                FROM #Numbers
                GROUP BY n % 10000
            ) AS g
            OPTION ($hint);

            INSERT INTO @runs (MaxDop, RepNo, ElapsedUs, ActualRows, GroupCount)
            VALUES ($dop, @rep, DATEDIFF_BIG(MICROSECOND, @start, SYSUTCDATETIME()), @cnt, @grp);
            SET @rep = @rep + 1;
        END
"@
    }

    $query = @"
        SET NOCOUNT ON;
        DECLARE @rows BIGINT = $RowCount, @repeat INT = $Repeat, @rep INT;
        DECLARE @start DATETIME2(7), @grp BIGINT, @cnt BIGINT, @chk BIGINT;
        DECLARE @runs TABLE (MaxDop INT NOT NULL, RepNo INT NOT NULL, ElapsedUs BIGINT NOT NULL, ActualRows BIGINT NULL, GroupCount BIGINT NULL);

        CREATE TABLE #Numbers (n BIGINT NOT NULL PRIMARY KEY CLUSTERED);
        $(Get-TallySql)
        INSERT INTO #Numbers WITH (TABLOCK) (n)
        SELECT n FROM Tally;

        -- Warm scan so the data is in the buffer pool
        SELECT @cnt = COUNT_BIG(*) FROM #Numbers;

$($blocks -join "`n")

        DROP TABLE #Numbers;
        SELECT MaxDop, RepNo, ElapsedUs, ActualRows, GroupCount FROM @runs ORDER BY MaxDop, RepNo;
"@

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $rows = @(Invoke-SqlQuery -Query $query)
    $stopwatch.Stop()

    $results = foreach ($dop in $MaxDopList) {
        $result = Initialize-BenchmarkResult -TestName "${TestName}_MAXDOP$dop" -MetricName 'RowsPerSec' -MetricUnit 'rows/sec'
        $result.TestMaxDop = $dop
        $result.ForcedParallelPlan = ($ForceParallel -and $dop -ne 1)
        $rates = New-Object System.Collections.Generic.List[object]
        $elapsed = New-Object System.Collections.Generic.List[object]
        foreach ($row in @($rows | Where-Object { [int]$_.MaxDop -eq $dop })) {
            $us = ConvertFrom-DbValue $row.ElapsedUs
            $actualRows = ConvertFrom-DbValue $row.ActualRows
            $rates.Add((Get-SafeRate -Amount $actualRows -ElapsedUs $us))
            $elapsed.Add($us)
            $result.RowCount = $actualRows
        }
        # Client time covers the whole batch (data load + every MAXDOP value).
        $result.ClientElapsedMs = $stopwatch.ElapsedMilliseconds
        Complete-BenchmarkResult -Result $result -RepMetricValues $rates.ToArray() -RepElapsedUs $elapsed.ToArray()
        $result
    }
    return $results
}

function Invoke-CompressionBenchmark {
    param([int]$DataSizeKB, [int]$Passes, [int]$Repeat, [string]$TestName = "Compression_Test")

    Write-BenchmarkLog "Running $TestName benchmark (${DataSizeKB} KB x $Passes passes x $Repeat)..."
    $result = Initialize-BenchmarkResult -TestName $TestName -MetricName 'ThroughputMBps' -MetricUnit 'MB/s'

    # Deterministic, moderately compressible text built before the timer (FOR XML PATH works on 2016).
    $query = @"
        SET NOCOUNT ON;
        DECLARE @targetBytes BIGINT = CAST($DataSizeKB AS BIGINT) * 1024;
        DECLARE @rows BIGINT = @targetBytes / 8;
        DECLARE @m1 BIGINT = 2654435761;
        DECLARE @repeat INT = $Repeat, @rep INT = 1, @passes INT = $Passes, @p INT;
        DECLARE @text VARCHAR(MAX), @data VARBINARY(MAX), @c VARBINARY(MAX), @d VARBINARY(MAX);
        DECLARE @bytes BIGINT, @start DATETIME2(7), @us BIGINT;
        DECLARE @runs TABLE (RepNo INT NOT NULL, ElapsedUs BIGINT NOT NULL, BytesProcessed BIGINT NOT NULL,
                             OriginalBytes BIGINT NOT NULL, CompressedBytes BIGINT NOT NULL);

        $(Get-TallySql)
        SELECT @text = (
            SELECT CONCAT(n, ',', (n * @m1) % 1000003, ';')
            FROM Tally
            ORDER BY n
            FOR XML PATH(''), TYPE
        ).value('.', 'VARCHAR(MAX)');

        SET @data = CAST(LEFT(@text, @targetBytes) AS VARBINARY(MAX));
        SET @text = NULL;

        IF ISNULL(DATALENGTH(@data), 0) = 0
            RAISERROR('Compression test data could not be generated', 16, 1);

        WHILE @rep <= @repeat
        BEGIN
            SET @p = 0;
            SET @bytes = 0;
            SET @start = SYSUTCDATETIME();

            WHILE @p < @passes
            BEGIN
                SET @c = COMPRESS(@data);
                SET @d = DECOMPRESS(@c);
                SET @bytes = @bytes + DATALENGTH(@data);
                SET @p = @p + 1;
            END

            SET @us = DATEDIFF_BIG(MICROSECOND, @start, SYSUTCDATETIME());
            IF DATALENGTH(@d) <> DATALENGTH(@data)
                RAISERROR('DECOMPRESS returned a different size than the original data', 16, 1);

            INSERT INTO @runs (RepNo, ElapsedUs, BytesProcessed, OriginalBytes, CompressedBytes)
            VALUES (@rep, @us, @bytes, DATALENGTH(@data), DATALENGTH(@c));
            SET @rep = @rep + 1;
        END

        SELECT RepNo, ElapsedUs, BytesProcessed, OriginalBytes, CompressedBytes,
               CAST(100.0 * (1.0 - CAST(CompressedBytes AS FLOAT) / NULLIF(OriginalBytes, 0)) AS DECIMAL(9,2)) AS CompressionRatio
        FROM @runs ORDER BY RepNo;
"@

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $rows = @(Invoke-SqlQuery -Query $query)
    $stopwatch.Stop()

    $rates = New-Object System.Collections.Generic.List[object]
    $elapsed = New-Object System.Collections.Generic.List[object]
    foreach ($row in $rows) {
        $us = ConvertFrom-DbValue $row.ElapsedUs
        $bytes = ConvertFrom-DbValue $row.BytesProcessed
        $mb = if ($null -ne $bytes) { [double]$bytes / 1048576.0 } else { $null }
        $rates.Add((Get-SafeRate -Amount $mb -ElapsedUs $us))
        $elapsed.Add($us)
        $original = ConvertFrom-DbValue $row.OriginalBytes
        if ($null -ne $original) { $result.DataSizeMB = [Math]::Round([double]$original / 1048576.0, 2) }
        $ratio = ConvertFrom-DbValue $row.CompressionRatio
        if ($null -ne $ratio) { $result.CompressionRatio = [double]$ratio }
        $result.Iterations = $Passes
    }
    $result.ClientElapsedMs = $stopwatch.ElapsedMilliseconds
    Complete-BenchmarkResult -Result $result -RepMetricValues $rates.ToArray() -RepElapsedUs $elapsed.ToArray()
    return $result
}

function Invoke-MemoryBandwidthBenchmark {
    param([long]$RowCount, [int]$Passes, [int]$Repeat, [string]$TestName = "Memory_Bandwidth")

    Write-BenchmarkLog "Running $TestName benchmark ($RowCount rows x $Passes scans x $Repeat)..."
    $result = Initialize-BenchmarkResult -TestName $TestName -MetricName 'ThroughputMBps' -MetricUnit 'MB/s'

    # Buffer-pool scan throughput: bytes come from the pages actually allocated by the table.
    $query = @"
        SET NOCOUNT ON;
        DECLARE @rows BIGINT = $RowCount, @repeat INT = $Repeat, @rep INT = 1, @passes INT = $Passes, @p INT;
        DECLARE @start DATETIME2(7), @pages BIGINT, @s1 BIGINT, @s2 BIGINT, @s3 FLOAT, @cnt BIGINT, @scanned BIGINT;
        DECLARE @runs TABLE (RepNo INT NOT NULL, ElapsedUs BIGINT NOT NULL, RowsScanned BIGINT NULL, Pages BIGINT NULL);

        CREATE TABLE #BenchData (
            ID INT NOT NULL,
            Val1 BIGINT NOT NULL,
            Val2 BIGINT NOT NULL,
            Val3 FLOAT NOT NULL,
            Padding CHAR(100) NOT NULL DEFAULT ''
        );

        $(Get-TallySql)
        INSERT INTO #BenchData WITH (TABLOCK) (ID, Val1, Val2, Val3)
        SELECT n, n * 17, n * 31, CAST(n AS FLOAT) * 1.5
        FROM Tally;

        SELECT @pages = SUM(used_page_count)
        FROM tempdb.sys.dm_db_partition_stats
        WHERE object_id = OBJECT_ID(N'tempdb..#BenchData');

        -- Warm scan so every page is in the buffer pool
        SELECT @cnt = COUNT_BIG(*) FROM #BenchData OPTION (MAXDOP 1);

        WHILE @rep <= @repeat
        BEGIN
            SET @p = 0;
            SET @scanned = 0;
            SET @start = SYSUTCDATETIME();

            WHILE @p < @passes
            BEGIN
                SELECT @s1 = SUM(Val1), @s2 = SUM(Val2), @s3 = SUM(Val3), @cnt = COUNT_BIG(*)
                FROM #BenchData
                OPTION (MAXDOP 1);
                SET @scanned = @scanned + @cnt;
                SET @p = @p + 1;
            END

            INSERT INTO @runs (RepNo, ElapsedUs, RowsScanned, Pages)
            VALUES (@rep, DATEDIFF_BIG(MICROSECOND, @start, SYSUTCDATETIME()), @scanned, @pages);
            SET @rep = @rep + 1;
        END

        DROP TABLE #BenchData;
        SELECT RepNo, ElapsedUs, RowsScanned, Pages FROM @runs ORDER BY RepNo;
"@

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $rows = @(Invoke-SqlQuery -Query $query)
    $stopwatch.Stop()

    $rates = New-Object System.Collections.Generic.List[object]
    $elapsed = New-Object System.Collections.Generic.List[object]
    foreach ($row in $rows) {
        $us = ConvertFrom-DbValue $row.ElapsedUs
        $pages = ConvertFrom-DbValue $row.Pages
        $mb = $null
        if ($null -ne $pages) {
            $tableMB = [double]$pages * 8192.0 / 1048576.0
            $result.DataSizeMB = [Math]::Round($tableMB, 2)
            $mb = $tableMB * $Passes
        }
        $rates.Add((Get-SafeRate -Amount $mb -ElapsedUs $us))
        $elapsed.Add($us)
        $scanned = ConvertFrom-DbValue $row.RowsScanned
        if ($null -ne $scanned -and $Passes -gt 0) { $result.RowCount = [long]($scanned / $Passes) }
        $result.Iterations = $Passes
    }
    $result.ClientElapsedMs = $stopwatch.ElapsedMilliseconds
    Complete-BenchmarkResult -Result $result -RepMetricValues $rates.ToArray() -RepElapsedUs $elapsed.ToArray()
    return $result
}

function Invoke-SortBenchmark {
    param([long]$RowCount, [int]$Repeat, [string]$TestName = "Sort_InMemory")

    Write-BenchmarkLog "Running $TestName benchmark ($RowCount rows x 3 sorts x $Repeat)..."
    $result = Initialize-BenchmarkResult -TestName $TestName -MetricName 'RowsPerSec' -MetricUnit 'rows/sec'

    # OFFSET <rows-1> ... FETCH NEXT 1 forces a full sort of every row without writing the result to tempdb.
    # The offset is a literal so the optimizer sizes the memory grant for all rows; MIN_GRANT_PERCENT avoids spills.
    $offset = $RowCount - 1
    $sortHint = "OPTION (MAXDOP 1, MIN_GRANT_PERCENT = 25)"
    $query = @"
        SET NOCOUNT ON;
        DECLARE @rows BIGINT = $RowCount, @repeat INT = $Repeat, @rep INT = 1;
        DECLARE @m1 BIGINT = 2654435761, @m2 BIGINT = 2246822519;
        DECLARE @start DATETIME2(7), @numUs BIGINT, @strUs BIGINT, @multiUs BIGINT;
        DECLARE @id INT, @k1 BIGINT, @k2 NVARCHAR(50), @v BIGINT, @dummy BIGINT, @actualRows BIGINT;
        DECLARE @runs TABLE (RepNo INT NOT NULL, NumericUs BIGINT NOT NULL, StringUs BIGINT NOT NULL, MultiUs BIGINT NOT NULL);

        CREATE TABLE #SortSource (
            ID INT NOT NULL,
            SortKey1 BIGINT NOT NULL,
            SortKey2 NVARCHAR(50) NOT NULL,
            Val1 BIGINT NOT NULL
        );

        $(Get-TallySql)
        INSERT INTO #SortSource WITH (TABLOCK) (ID, SortKey1, SortKey2, Val1)
        SELECT n,
               (n * @m1) % 1000000,
               RIGHT(N'0000000000' + CAST((n * @m2) % 100000 AS NVARCHAR(10)), 10),
               n * 17
        FROM Tally;

        -- Warmup: ensure data is in buffer pool (and count the rows actually sorted)
        SELECT @dummy = SUM(SortKey1), @actualRows = COUNT_BIG(*) FROM #SortSource OPTION (MAXDOP 1);

        WHILE @rep <= @repeat
        BEGIN
            -- Sort by numeric key
            SET @start = SYSUTCDATETIME();
            SELECT @id = ID, @k1 = SortKey1, @k2 = SortKey2, @v = Val1
            FROM #SortSource
            ORDER BY SortKey1
            OFFSET $offset ROWS FETCH NEXT 1 ROWS ONLY
            $sortHint;
            SET @numUs = DATEDIFF_BIG(MICROSECOND, @start, SYSUTCDATETIME());

            -- Sort by string key
            SET @start = SYSUTCDATETIME();
            SELECT @id = ID, @k1 = SortKey1, @k2 = SortKey2, @v = Val1
            FROM #SortSource
            ORDER BY SortKey2
            OFFSET $offset ROWS FETCH NEXT 1 ROWS ONLY
            $sortHint;
            SET @strUs = DATEDIFF_BIG(MICROSECOND, @start, SYSUTCDATETIME());

            -- Sort by multiple keys
            SET @start = SYSUTCDATETIME();
            SELECT @id = ID, @k1 = SortKey1, @k2 = SortKey2, @v = Val1
            FROM #SortSource
            ORDER BY SortKey1, SortKey2 DESC
            OFFSET $offset ROWS FETCH NEXT 1 ROWS ONLY
            $sortHint;
            SET @multiUs = DATEDIFF_BIG(MICROSECOND, @start, SYSUTCDATETIME());

            INSERT INTO @runs (RepNo, NumericUs, StringUs, MultiUs) VALUES (@rep, @numUs, @strUs, @multiUs);
            SET @rep = @rep + 1;
        END

        DROP TABLE #SortSource;
        SELECT RepNo, NumericUs, StringUs, MultiUs, @actualRows AS TotalRows FROM @runs ORDER BY RepNo;
"@

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $rows = @(Invoke-SqlQuery -Query $query)
    $stopwatch.Stop()

    $rates = New-Object System.Collections.Generic.List[object]
    $elapsed = New-Object System.Collections.Generic.List[object]
    $numeric = New-Object System.Collections.Generic.List[object]
    $string = New-Object System.Collections.Generic.List[object]
    $multi = New-Object System.Collections.Generic.List[object]
    foreach ($row in $rows) {
        $n = [double](ConvertFrom-DbValue $row.NumericUs)
        $s = [double](ConvertFrom-DbValue $row.StringUs)
        $m = [double](ConvertFrom-DbValue $row.MultiUs)
        $total = $n + $s + $m
        $sortedRows = [double](ConvertFrom-DbValue $row.TotalRows)
        $rates.Add((Get-SafeRate -Amount (3 * $sortedRows) -ElapsedUs $total))
        $elapsed.Add($total)
        $numeric.Add($n)
        $string.Add($s)
        $multi.Add($m)
        $result.RowCount = [long]$sortedRows
    }
    $result.ClientElapsedMs = $stopwatch.ElapsedMilliseconds
    Complete-BenchmarkResult -Result $result -RepMetricValues $rates.ToArray() -RepElapsedUs $elapsed.ToArray()
    foreach ($pair in @(@('NumericSortMs', $numeric), @('StringSortMs', $string), @('MultiKeySortMs', $multi))) {
        $medianUs = Get-MedianValue -Values $pair[1].ToArray()
        if ($null -ne $medianUs) { $result[$pair[0]] = [Math]::Round($medianUs / 1000.0, 3) }
    }
    return $result
}

function Invoke-IndexSeekScanBenchmark {
    param([long]$RowCount, [int]$SeekIterations, [int]$Repeat, [string]$TestName = "Index_SeekScan")

    Write-BenchmarkLog "Running $TestName benchmark ($RowCount rows, $SeekIterations seeks x $Repeat)..."
    $result = Initialize-BenchmarkResult -TestName $TestName -MetricName 'SeeksPerSec' -MetricUnit 'seeks/sec'
    $result.SeekIterations = $SeekIterations

    $query = @"
        SET NOCOUNT ON;
        DECLARE @rows BIGINT = $RowCount, @repeat INT = $Repeat, @rep INT = 1;
        DECLARE @m1 BIGINT = 2654435761;

        -- Create temp table with clustered index; non-clustered indexes are built after the load
        CREATE TABLE #IndexTest (
            ID INT NOT NULL PRIMARY KEY CLUSTERED,
            LookupKey INT NOT NULL,
            Category INT NOT NULL,
            Val1 BIGINT NOT NULL,
            Val2 BIGINT NOT NULL,
            Padding CHAR(50) NOT NULL DEFAULT ''
        );

        $(Get-TallySql)
        INSERT INTO #IndexTest WITH (TABLOCK) (ID, LookupKey, Category, Val1, Val2)
        SELECT n,
               (n * @m1) % @rows,  -- deterministic pseudo-random lookup key
               n % 100,            -- 100 categories
               n * 17,
               n * 31
        FROM Tally;

        CREATE NONCLUSTERED INDEX IX_LookupKey ON #IndexTest (LookupKey) INCLUDE (Val1);
        CREATE NONCLUSTERED INDEX IX_Category ON #IndexTest (Category) INCLUDE (Val1, Val2);

        -- Warmup: ensure indexes are in buffer pool
        DECLARE @dummy BIGINT;
        SELECT @dummy = SUM(Val1) FROM #IndexTest WITH (INDEX(IX_LookupKey));
        SELECT @dummy = SUM(Val1) FROM #IndexTest WITH (INDEX(IX_Category));
        SELECT @dummy = SUM(Val1) FROM #IndexTest;

        DECLARE @start DATETIME2(7);
        DECLARE @i INT, @result BIGINT, @seeks BIGINT;
        DECLARE @seekIterations INT = $SeekIterations;
        DECLARE @maxKey INT = $RowCount;
        DECLARE @clusteredUs BIGINT, @ncUs BIGINT, @rangeUs BIGINT, @fullUs BIGINT;
        DECLARE @runs TABLE (RepNo INT NOT NULL, Seeks BIGINT NOT NULL, ClusteredUs BIGINT NOT NULL, NcUs BIGINT NOT NULL,
                             RangeUs BIGINT NOT NULL, FullUs BIGINT NOT NULL);

        WHILE @rep <= @repeat
        BEGIN
            SET @result = 0;
            SET @seeks = 0;

            -- Test 1: Clustered Index Seeks (point lookups)
            SET @i = 0;
            SET @start = SYSUTCDATETIME();
            WHILE @i < @seekIterations
            BEGIN
                SELECT @result = @result + ISNULL(Val1, 0)
                FROM #IndexTest
                WHERE ID = (@i % @maxKey) + 1;
                SET @i = @i + 1;
            END
            SET @clusteredUs = DATEDIFF_BIG(MICROSECOND, @start, SYSUTCDATETIME());
            SET @seeks = @seeks + @i;

            -- Test 2: Non-Clustered Index Seeks
            SET @i = 0;
            SET @start = SYSUTCDATETIME();
            WHILE @i < @seekIterations
            BEGIN
                SELECT @result = @result + ISNULL(Val1, 0)
                FROM #IndexTest
                WHERE LookupKey = (@i % @maxKey);
                SET @i = @i + 1;
            END
            SET @ncUs = DATEDIFF_BIG(MICROSECOND, @start, SYSUTCDATETIME());
            SET @seeks = @seeks + @i;

            -- Test 3: Index Range Scan (category lookup - ~1% of rows each)
            SET @i = 0;
            SET @start = SYSUTCDATETIME();
            WHILE @i < 100  -- 100 categories
            BEGIN
                SELECT @result = @result + ISNULL(SUM(Val1 + Val2), 0)
                FROM #IndexTest
                WHERE Category = @i;
                SET @i = @i + 1;
            END
            SET @rangeUs = DATEDIFF_BIG(MICROSECOND, @start, SYSUTCDATETIME());

            -- Test 4: Full Clustered Index Scan
            SET @start = SYSUTCDATETIME();
            SELECT @result = SUM(Val1 + Val2)
            FROM #IndexTest
            OPTION (MAXDOP 1);
            SET @fullUs = DATEDIFF_BIG(MICROSECOND, @start, SYSUTCDATETIME());

            INSERT INTO @runs (RepNo, Seeks, ClusteredUs, NcUs, RangeUs, FullUs)
            VALUES (@rep, @seeks, @clusteredUs, @ncUs, @rangeUs, @fullUs);
            SET @rep = @rep + 1;
        END

        DROP TABLE #IndexTest;
        SELECT RepNo, Seeks, ClusteredUs, NcUs, RangeUs, FullUs FROM @runs ORDER BY RepNo;
"@

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $rows = @(Invoke-SqlQuery -Query $query)
    $stopwatch.Stop()

    $rates = New-Object System.Collections.Generic.List[object]
    $elapsed = New-Object System.Collections.Generic.List[object]
    $parts = @{
        ClusteredSeekMs    = New-Object System.Collections.Generic.List[object]
        NonClusteredSeekMs = New-Object System.Collections.Generic.List[object]
        RangeScanMs        = New-Object System.Collections.Generic.List[object]
        FullScanMs         = New-Object System.Collections.Generic.List[object]
    }
    foreach ($row in $rows) {
        $c = [double](ConvertFrom-DbValue $row.ClusteredUs)
        $nc = [double](ConvertFrom-DbValue $row.NcUs)
        $r = [double](ConvertFrom-DbValue $row.RangeUs)
        $f = [double](ConvertFrom-DbValue $row.FullUs)
        $rates.Add((Get-SafeRate -Amount (ConvertFrom-DbValue $row.Seeks) -ElapsedUs ($c + $nc)))
        $elapsed.Add($c + $nc + $r + $f)
        $parts.ClusteredSeekMs.Add($c)
        $parts.NonClusteredSeekMs.Add($nc)
        $parts.RangeScanMs.Add($r)
        $parts.FullScanMs.Add($f)
    }
    $result.RowCount = $RowCount
    $result.Iterations = 2 * $SeekIterations
    $result.ClientElapsedMs = $stopwatch.ElapsedMilliseconds
    Complete-BenchmarkResult -Result $result -RepMetricValues $rates.ToArray() -RepElapsedUs $elapsed.ToArray()
    foreach ($key in $parts.Keys) {
        $medianUs = Get-MedianValue -Values $parts[$key].ToArray()
        if ($null -ne $medianUs) { $result[$key] = [Math]::Round($medianUs / 1000.0, 3) }
    }
    return $result
}

function Get-ConcurrencySessionList {
    # Session counts 1, physical cores and logical CPUs (sorted, duplicates removed).
    param([int]$PhysicalCores, [int]$LogicalCPUs)
    return @(@(1, $PhysicalCores, $LogicalCPUs) | Where-Object { $_ -ge 1 } | Sort-Object -Unique)
}

function Get-SqlClientConnectionType {
    # Microsoft.Data.SqlClient is loaded by the SqlServer module v21+; System.Data.SqlClient is the fallback.
    foreach ($typeName in @('Microsoft.Data.SqlClient.SqlConnection', 'System.Data.SqlClient.SqlConnection')) {
        $type = $typeName -as [type]
        if ($type) { return $type }
    }
    return $null
}

function Get-ConcurrencyConnectionString {
    # Builds the ADO.NET connection string with the provider's own builder (no manual quoting of secrets).
    param([type]$ConnectionType)

    $builderType = $ConnectionType.Assembly.GetType("$($ConnectionType.Namespace).SqlConnectionStringBuilder")
    $builder = $builderType::new()
    # PowerShell adapts connection string builders as dictionaries, so set values by keyword.
    $builder['Data Source'] = $ServerInstance
    $builder['Initial Catalog'] = $Database
    $builder['Application Name'] = 'SqlCpuBenchmark'
    $builder['Pooling'] = $false
    $builder['Connect Timeout'] = 30
    if ($TrustServerCertificate) { $builder['TrustServerCertificate'] = $true }
    if ($Credential -ne [System.Management.Automation.PSCredential]::Empty) {
        $builder['User ID'] = $Credential.UserName
        $builder['Password'] = $Credential.GetNetworkCredential().Password
    }
    else {
        $builder['Integrated Security'] = $true
    }
    return $builder.ConnectionString
}

# Runs inside a pool runspace: no script functions are visible there, so everything arrives as arguments.
$script:ConcurrencySessionScript = {
    param($ConnectionType, $ConnectionString, $Sql, $CommandTimeout, $Ready, $Gate, $Control, $GateTimeoutMs)

    $connection = $null
    $signaled = $false
    try {
        $connection = $ConnectionType::new($ConnectionString)
        $connection.Open()
        $command = $connection.CreateCommand()
        $command.CommandText = 'SELECT 1;'
        $null = $command.ExecuteScalar()

        $null = $Ready.Signal()
        $signaled = $true
        if (-not $Gate.Wait($GateTimeoutMs)) { throw 'Timed out waiting for the synchronized start' }
        if ($Control.Abort) { throw 'Round aborted before start' }

        $command.CommandText = $Sql
        $command.CommandTimeout = $CommandTimeout
        $reader = $command.ExecuteReader()
        try {
            if (-not $reader.Read()) { throw 'The session returned no result row' }
            [PSCustomObject]@{
                Success   = $true
                ElapsedUs = $reader.GetInt64($reader.GetOrdinal('ElapsedUs'))
                StartUtc  = $reader.GetDateTime($reader.GetOrdinal('StartUtc'))
                EndUtc    = $reader.GetDateTime($reader.GetOrdinal('EndUtc'))
                Error     = $null
            }
        }
        finally {
            $reader.Dispose()
        }
    }
    catch {
        [PSCustomObject]@{ Success = $false; ElapsedUs = $null; StartUtc = $null; EndUtc = $null; Error = $_.Exception.Message }
    }
    finally {
        if (-not $signaled) { $null = $Ready.Signal() }
        if ($connection) { $connection.Dispose() }
    }
}

function Invoke-ConcurrencyRound {
    # Starts N sessions, waits until all are connected, releases them together and returns the wall time
    # measured on the server clock: max(EndUtc) - min(StartUtc).
    param(
        $Pool,
        [int]$Sessions,
        [type]$ConnectionType,
        [string]$ConnectionString,
        [string]$Sql
    )

    $ready = New-Object System.Threading.CountdownEvent -ArgumentList $Sessions
    $gate = New-Object System.Threading.ManualResetEventSlim -ArgumentList $false
    $control = [hashtable]::Synchronized(@{ Abort = $false })
    $jobs = New-Object System.Collections.Generic.List[object]
    $scriptText = $script:ConcurrencySessionScript.ToString()
    try {
        for ($s = 0; $s -lt $Sessions; $s++) {
            $ps = [powershell]::Create()
            $ps.RunspacePool = $Pool
            $null = $ps.AddScript($scriptText)
            $null = $ps.AddArgument($ConnectionType).AddArgument($ConnectionString).AddArgument($Sql)
            $null = $ps.AddArgument($QueryTimeout).AddArgument($ready).AddArgument($gate).AddArgument($control).AddArgument(300000)
            $jobs.Add([PSCustomObject]@{ PowerShell = $ps; Handle = $ps.BeginInvoke() })
        }

        $allReady = $ready.Wait(120000)
        if (-not $allReady) { $control.Abort = $true }
        $gate.Set()

        $outputs = foreach ($job in $jobs) {
            $out = $job.PowerShell.EndInvoke($job.Handle)
            if ($out -and $out.Count -gt 0) {
                $out[0]
            }
            else {
                $streamError = @($job.PowerShell.Streams.Error) | Select-Object -First 1
                [PSCustomObject]@{ Success = $false; Error = "Session produced no output. $streamError" }
            }
        }

        if (-not $allReady) { throw "Not all $Sessions sessions connected within 120 seconds" }
        $failedSessions = @($outputs | Where-Object { -not $_.Success })
        if ($failedSessions.Count -gt 0) {
            throw "$($failedSessions.Count) of $Sessions sessions failed: $($failedSessions[0].Error)"
        }

        $minStart = @($outputs | ForEach-Object { $_.StartUtc } | Sort-Object)[0]
        $maxEnd = @($outputs | ForEach-Object { $_.EndUtc } | Sort-Object -Descending)[0]
        return [double](($maxEnd - $minStart).Ticks / 10)
    }
    finally {
        foreach ($job in $jobs) { $job.PowerShell.Dispose() }
        $ready.Dispose()
        $gate.Dispose()
    }
}

function Invoke-ConcurrencyBenchmark {
    param([int[]]$SessionCounts, [long]$Iterations, [int]$Repeat)

    $results = New-Object System.Collections.Generic.List[object]
    $connectionType = Get-SqlClientConnectionType
    if ($null -eq $connectionType) {
        foreach ($n in $SessionCounts) {
            $failedResult = Initialize-BenchmarkResult -TestName "CPU_Integer_Concurrent_${n}Sessions" -MetricName 'IterationsPerSec' -MetricUnit 'iter/sec'
            $failedResult.Status = 'Failed'
            $failedResult.ErrorMessage = 'No ADO.NET SqlClient provider (Microsoft.Data.SqlClient or System.Data.SqlClient) is loaded'
            $results.Add($failedResult)
        }
        return $results.ToArray()
    }

    $connectionString = Get-ConcurrencyConnectionString -ConnectionType $connectionType
    $sessionSql = Get-IntegerLoopSql -Iterations $Iterations -Repeat 1
    $maxSessions = [int](($SessionCounts | Measure-Object -Maximum).Maximum)
    Write-BenchmarkLog "Concurrency test: $($connectionType.FullName), sessions $($SessionCounts -join ', '), $Iterations iterations per session"

    $pool = [runspacefactory]::CreateRunspacePool(1, $maxSessions)
    $pool.Open()
    try {
        $singleSessionRate = $null
        foreach ($n in $SessionCounts) {
            $testName = "CPU_Integer_Concurrent_${n}Sessions"
            Write-BenchmarkLog "Running $testName benchmark ($n x $Iterations iterations x $Repeat)..."
            $result = Initialize-BenchmarkResult -TestName $testName -MetricName 'IterationsPerSec' -MetricUnit 'iter/sec'
            $result.Sessions = $n
            $result.Iterations = [long]$n * $Iterations

            $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
            try {
                $rates = New-Object System.Collections.Generic.List[object]
                $elapsed = New-Object System.Collections.Generic.List[object]
                for ($rep = 1; $rep -le $Repeat; $rep++) {
                    $wallUs = Invoke-ConcurrencyRound -Pool $pool -Sessions $n -ConnectionType $connectionType -ConnectionString $connectionString -Sql $sessionSql
                    $rates.Add((Get-SafeRate -Amount ([double]$n * $Iterations) -ElapsedUs $wallUs))
                    $elapsed.Add($wallUs)
                }
                Complete-BenchmarkResult -Result $result -RepMetricValues $rates.ToArray() -RepElapsedUs $elapsed.ToArray()
                if ($n -eq 1 -and $result.Status -eq 'Success') { $singleSessionRate = $result.MetricValue }
                if ($singleSessionRate -and $result.MetricValue) {
                    $result.ScalingEfficiencyPct = [Math]::Round(100.0 * $result.MetricValue / ($n * $singleSessionRate), 1)
                }
            }
            catch {
                $failureMessage = ($_.Exception.Message -replace '[\r\n]+', ' ').Trim()
                Write-BenchmarkLog "$testName failed: $failureMessage" -Level "ERROR"
                $result.Status = 'Failed'
                $result.ErrorMessage = $failureMessage
            }
            $stopwatch.Stop()
            $result.ClientElapsedMs = $stopwatch.ElapsedMilliseconds
            $results.Add($result)
        }
    }
    finally {
        $pool.Close()
        $pool.Dispose()
    }
    return $results.ToArray()
}

#endregion

#region Results Storage

function ConvertTo-CsvValue {
    # Culture-independent CSV cell text: invariant numbers, True/False, empty for null/DBNull.
    param($Value)
    if ($null -eq $Value -or $Value -is [System.DBNull]) { return '' }
    if ($Value -is [bool]) { if ($Value) { return 'True' } else { return 'False' } }
    if ($Value -is [System.DateTime]) { return $Value.ToString('o', [System.Globalization.CultureInfo]::InvariantCulture) }
    if ($Value -is [System.IFormattable]) { return $Value.ToString($null, [System.Globalization.CultureInfo]::InvariantCulture) }
    return [string]$Value
}

function ConvertTo-SafeFileName {
    # HOST\INST -> HOST_INST; also strips characters that are invalid on Windows or Linux.
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return 'UnknownServer' }
    $invalid = @([System.IO.Path]::GetInvalidFileNameChars()) + @('\', '/', ':', '*', '?', '"', '<', '>', '|')
    $pattern = '[' + (($invalid | Sort-Object -Unique | ForEach-Object { [regex]::Escape([string]$_) }) -join '') + '\s]'
    return ($Name -replace $pattern, '_')
}

function Save-ResultsToCsv {
    param(
        [hashtable]$HardwareInfo,
        [hashtable]$SqlInfo,
        [hashtable]$RunContext,
        [object[]]$BenchmarkResults,
        [string]$OutputPath
    )

    $fileName = "$(([string]$HardwareInfo.EC2InstanceType).Trim())_SqlCpuBenchmark_$(ConvertTo-SafeFileName -Name $HardwareInfo.ServerName)_$($RunContext.FileTimestamp).csv"
    $fullPath = Join-Path $OutputPath $fileName

    # Run-level values shared by every row.
    $runValues = @{
        Timestamp              = $RunContext.Timestamp
        MachineName            = $HardwareInfo.MachineName
        EC2InstanceType        = $HardwareInfo.EC2InstanceType
        CpuModel               = $HardwareInfo.CpuModel
        LogicalCPUs            = $HardwareInfo.LogicalCPUs
        PhysicalCores          = $HardwareInfo.PhysicalCores
        Sockets                = $HardwareInfo.Sockets
        SmtEnabled             = $HardwareInfo.SmtEnabled
        NumaNodes              = $HardwareInfo.NumaNodes
        PhysicalMemoryMB       = $HardwareInfo.PhysicalMemoryMB
        SqlVersion             = $SqlInfo.ProductVersion
        SqlEdition             = $SqlInfo.Edition
        MAXDOP                 = $HardwareInfo.MAXDOP
        DurationSeconds        = $RunContext.DurationSeconds
        RunId                  = $RunContext.RunId
        RunTimestamp           = $RunContext.RunTimestamp
        ServerName             = $HardwareInfo.ServerName
        WorkloadSize           = $RunContext.WorkloadSize
        Repeat                 = $RunContext.Repeat
        CpuClockSpeedMHz       = $HardwareInfo.CpuClockSpeedMHz
        CoresPerSocket         = $HardwareInfo.CoresPerSocket
        Collation              = $SqlInfo.Collation
        CostThreshold          = $HardwareInfo.CostThreshold
        PowerPlan              = $HardwareInfo.PowerPlan
        VirtualMachineType     = $HardwareInfo.VirtualMachineType
        ResourceGovernorMaxDop = $HardwareInfo.ResourceGovernorMaxDop
        PreRunSqlCpuPct        = $HardwareInfo.PreRunSqlCpuPct
        PreRunSystemIdlePct    = $HardwareInfo.PreRunSystemIdlePct
        PreRunActiveRequests   = $HardwareInfo.PreRunActiveRequests
        SqlMajorVersion        = $SqlInfo.SqlMajorVersion
        HostPlatform           = $HardwareInfo.HostPlatform
        HardwareInfoSource     = $HardwareInfo.HardwareInfoSource
        BenchmarkVersion       = $script:BenchmarkVersion
    }

    $rows = foreach ($result in $BenchmarkResults) {
        $row = [ordered]@{}
        foreach ($column in $script:CsvColumns) {
            $value = if ($result.ContainsKey($column)) { $result[$column] } else { $runValues[$column] }
            if ($column -eq 'ErrorMessage' -and $value) {
                $value = ([string]$value -replace '[\r\n]+', ' ')
                if ($value.Length -gt 1000) { $value = $value.Substring(0, 1000) }
            }
            $row[$column] = ConvertTo-CsvValue -Value $value
        }
        [PSCustomObject]$row
    }

    $rows | Export-Csv -LiteralPath $fullPath -NoTypeInformation -Encoding UTF8
    Write-BenchmarkLog "Results saved to: $fullPath" -Level "SUCCESS"
    return $fullPath
}

#endregion

#region Main Execution

function Format-BenchmarkNumber {
    param($Value, [string]$Unit)
    if ($null -eq $Value) { return 'n/a' }
    $number = [double]$Value
    if ($Unit -eq 'MB/s' -or $Unit -eq 'ms' -or [Math]::Abs($number) -lt 1000) { return $number.ToString('N2') }
    return $number.ToString('N0')
}

function Show-BenchmarkSummary {
    param([object[]]$Results, [string]$Size, [int]$RepeatCount)

    Write-Host ""
    Write-Host "Benchmark Results Summary (median of $RepeatCount run(s), WorkloadSize $Size):" -ForegroundColor Green
    Write-Host ""

    foreach ($r in $Results) {
        if ($r.Status -ne 'Success') {
            Write-Host ("  {0,-38} : FAILED: {1}" -f $r.TestName, $r.ErrorMessage) -ForegroundColor Red
            continue
        }
        $line = "  {0,-38} : {1,16} {2,-9}" -f $r.TestName, (Format-BenchmarkNumber -Value $r.MetricValue -Unit $r.MetricUnit), $r.MetricUnit
        if ($RepeatCount -gt 1) {
            $line += " (min {0} / max {1}, CV {2:N1}%)" -f (Format-BenchmarkNumber -Value $r.MetricMin -Unit $r.MetricUnit), (Format-BenchmarkNumber -Value $r.MetricMax -Unit $r.MetricUnit), [double]$r.MetricCVPct
        }
        Write-Host $line -ForegroundColor White

        # Sub-metrics for Sort, Index and concurrency tests
        if ($null -ne $r.NumericSortMs) {
            Write-Host ("    - Numeric Sort: {0} ms | String Sort: {1} ms | Multi-Key: {2} ms" -f $r.NumericSortMs, $r.StringSortMs, $r.MultiKeySortMs) -ForegroundColor Gray
        }
        if ($null -ne $r.ClusteredSeekMs) {
            Write-Host ("    - Clustered Seek: {0} ms | NC Seek: {1} ms | Range: {2} ms | Full Scan: {3} ms ({4} seeks per type)" -f $r.ClusteredSeekMs, $r.NonClusteredSeekMs, $r.RangeScanMs, $r.FullScanMs, $r.SeekIterations) -ForegroundColor Gray
        }
        if ($null -ne $r.ScalingEfficiencyPct) {
            Write-Host ("    - {0} session(s), scaling efficiency {1:N1}% vs 1 session" -f $r.Sessions, [double]$r.ScalingEfficiencyPct) -ForegroundColor Gray
        }
    }

    # Parallel speedup vs MAXDOP 1
    $parallel = @($Results | Where-Object { $_.TestName -like 'Parallel_Query_MAXDOP*' -and $_.Status -eq 'Success' -and $null -ne $_.MetricValue })
    $baseline = $parallel | Where-Object { $_.TestMaxDop -eq 1 } | Select-Object -First 1
    if ($baseline -and $parallel.Count -gt 1 -and [double]$baseline.MetricValue -gt 0) {
        $parts = foreach ($p in $parallel) {
            if ($p.TestMaxDop -ne 1) { "MAXDOP {0}: {1:N2}x" -f $p.TestMaxDop, ([double]$p.MetricValue / [double]$baseline.MetricValue) }
        }
        Write-Host ""
        Write-Host ("  Parallel speedup vs MAXDOP 1: {0}" -f ($parts -join ' | ')) -ForegroundColor Gray
    }
    Write-Host ""
}

function Start-Benchmark {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param()

    Write-Host ""
    Write-Host "=============================================" -ForegroundColor Cyan
    Write-Host "   SQL Server CPU Benchmark Tool v$($script:BenchmarkVersion)" -ForegroundColor Cyan
    Write-Host "=============================================" -ForegroundColor Cyan
    Write-Host ""

    $size = Resolve-WorkloadSize
    $workload = Get-WorkloadProfile -Size $size

    Initialize-SqlModule
    Initialize-SqlConnection

    if (-not (Test-Path -LiteralPath $OutputPath)) {
        try {
            $null = New-Item -ItemType Directory -Path $OutputPath -Force -ErrorAction Stop
            Write-BenchmarkLog "Created output folder $OutputPath"
        }
        catch {
            Write-BenchmarkLog "Could not create output folder ${OutputPath}: $($_.Exception.Message)" -Level "ERROR"
            exit 1
        }
    }

    Write-BenchmarkLog "Connecting to $ServerInstance..."
    $version = Test-SqlServerVersion

    # Collect system information
    $sqlInfo = Get-SqlServerInfo -Version $version
    $hardwareInfo = Get-ServerHardwareInfo -SqlInfo $sqlInfo

    $runStart = Get-Date
    $runContext = @{
        RunId           = [guid]::NewGuid().ToString()
        RunTimestamp    = $runStart.ToString('o', [System.Globalization.CultureInfo]::InvariantCulture)
        Timestamp       = $runStart.ToString('yyyy-MM-dd HH:mm:ss', [System.Globalization.CultureInfo]::InvariantCulture)
        FileTimestamp   = $runStart.ToString('yyyyMMdd_HHmmss', [System.Globalization.CultureInfo]::InvariantCulture)
        WorkloadSize    = $size
        Repeat          = $Repeat
        DurationSeconds = $(if ($script:BoundParams.ContainsKey('DurationSeconds')) { $DurationSeconds } else { $null })
    }

    # Display collected info
    $memoryGB = if ($null -ne $hardwareInfo.PhysicalMemoryMB) { [Math]::Round([double]$hardwareInfo.PhysicalMemoryMB / 1024, 1) } else { 'n/a' }
    $clock = if ($hardwareInfo.CpuClockSpeedMHz) { "$($hardwareInfo.CpuClockSpeedMHz) MHz" } else { 'Unknown' }
    Write-Host ""
    Write-Host "Hardware Information:" -ForegroundColor Yellow
    Write-Host "  Server Name:      $($hardwareInfo.ServerName)"
    Write-Host "  Machine Name:     $($hardwareInfo.MachineName)"
    Write-Host "  Physical Host:    $($hardwareInfo.PhysicalHostName) ($($hardwareInfo.HostPlatform), $(if ($hardwareInfo.IsLocalHost) { 'local' } else { 'remote' }))"
    Write-Host "  Hardware Source:  $($hardwareInfo.HardwareInfoSource)"
    Write-Host "  EC2 Instance:     $($hardwareInfo.EC2InstanceType)"
    Write-Host "  CPU Model:        $($hardwareInfo.CpuModel)"
    Write-Host "  CPU Clock Speed:  $clock"
    Write-Host "  Logical CPUs:     $($hardwareInfo.LogicalCPUs)"
    Write-Host "  Physical Cores:   $($hardwareInfo.PhysicalCores)"
    Write-Host "  Sockets:          $($hardwareInfo.Sockets)"
    Write-Host "  Cores/Socket:     $($hardwareInfo.CoresPerSocket)"
    Write-Host "  SMT (HT):         $(if ($hardwareInfo.SmtEnabled) { 'Enabled' } else { 'Disabled' })"
    Write-Host "  NUMA Nodes:       $($hardwareInfo.NumaNodes)"
    Write-Host "  Physical Memory:  $memoryGB GB"
    Write-Host "  Power Plan:       $($hardwareInfo.PowerPlan)"
    Write-Host "  Virtualization:   $($hardwareInfo.VirtualMachineType)"
    Write-Host ""
    Write-Host "SQL Server Information:" -ForegroundColor Yellow
    Write-Host "  Version:          $($sqlInfo.ProductVersion) ($($sqlInfo.ProductLevel))"
    Write-Host "  Edition:          $($sqlInfo.Edition)"
    Write-Host "  Collation:        $($sqlInfo.Collation)"
    Write-Host "  MAXDOP:           $($hardwareInfo.MAXDOP)"
    Write-Host "  Cost Threshold:   $($hardwareInfo.CostThreshold)"
    Write-Host "  RG MAX_DOP:       $($hardwareInfo.ResourceGovernorMaxDop)"
    Write-Host ""

    if ($hardwareInfo.ResourceGovernorMaxDop -and [int]$hardwareInfo.ResourceGovernorMaxDop -gt 0) {
        Write-BenchmarkLog "Resource Governor caps this session at MAX_DOP $($hardwareInfo.ResourceGovernorMaxDop); Parallel_Query tests above that value cannot use more threads" -Level "WARNING"
    }

    # Pre-run busy check
    try {
        $activity = Get-PreRunActivity -HostPlatform $hardwareInfo.HostPlatform
        foreach ($key in $activity.Keys) { $hardwareInfo[$key] = $activity[$key] }
        $idleText = if ($null -ne $activity.PreRunSystemIdlePct) { "$($activity.PreRunSystemIdlePct)%" } else { 'n/a' }
        Write-BenchmarkLog ("Pre-run activity: SQL CPU {0}%, system idle {1}, other active requests {2} (scheduler monitor samples about once a minute)" -f $activity.PreRunSqlCpuPct, $idleText, $activity.PreRunActiveRequests)
        $busy = (($null -ne $activity.PreRunSystemIdlePct) -and ([int]$activity.PreRunSystemIdlePct -lt 80)) -or
                (($null -ne $activity.PreRunSqlCpuPct) -and ([int]$activity.PreRunSqlCpuPct -gt 20)) -or
                (($null -ne $activity.PreRunActiveRequests) -and ([int]$activity.PreRunActiveRequests -gt 0))
        if ($busy) {
            Write-BenchmarkLog "The server does not look idle (idle < 80%, SQL CPU > 20% or other active requests). Results may be skewed; run during low activity." -Level "WARNING"
        }
    }
    catch {
        Write-BenchmarkLog "Pre-run activity check failed: $($_.Exception.Message)" -Level "WARNING"
    }

    $maxDopList = Get-ParallelMaxDopList -PhysicalCores $hardwareInfo.PhysicalCores -LogicalCPUs $hardwareInfo.LogicalCPUs
    $forceParallel = $false
    if (@($maxDopList | Where-Object { $_ -ne 1 }).Count -gt 0) { $forceParallel = Test-ParallelPlanHint }

    Write-BenchmarkLog "WorkloadSize: $size, Repeat: $Repeat (median reported), QueryTimeout: $(if ($QueryTimeout -gt 0) { "$QueryTimeout s" } else { 'none' })"
    Write-BenchmarkLog "Parallel test MAXDOP values: $($maxDopList -join ', ')"
    if ($IncludeSortTest) { Write-BenchmarkLog "Optional test enabled: Sort Benchmark" }
    if ($IncludeIndexTest) { Write-BenchmarkLog "Optional test enabled: Index Seek/Scan Benchmark" }
    if ($IncludeConcurrencyTest) { Write-BenchmarkLog "Optional test enabled: Concurrency Benchmark" }
    Write-Host ""

    $benchmarkResults = New-Object System.Collections.Generic.List[object]
    $csvPath = $null
    try {
        # Warmup
        if (-not $SkipWarmup) {
            Write-BenchmarkLog "Running warmup..."
            try {
                $null = Invoke-SqlQuery -Query (Get-IntegerLoopSql -Iterations 50000 -Repeat 1)
            }
            catch {
                Write-BenchmarkLog "Warmup failed: $($_.Exception.Message)" -Level "WARNING"
            }
            Start-Sleep -Seconds 2
        }

        Write-Host ""
        Write-Host "Running Benchmarks..." -ForegroundColor Yellow
        Write-Host "---------------------------------------------"

        # 1. CPU Integer (Single Thread)
        foreach ($r in (Invoke-BenchmarkTest -TestName 'CPU_Integer_SingleThread' -MetricName 'IterationsPerSec' -MetricUnit 'iter/sec' -ScriptBlock {
                    Invoke-CpuIntegerBenchmark -Iterations $workload.IntegerIterations -Repeat $Repeat })) { $benchmarkResults.Add($r) }

        # 2. CPU Float (Single Thread)
        foreach ($r in (Invoke-BenchmarkTest -TestName 'CPU_Float_SingleThread' -MetricName 'IterationsPerSec' -MetricUnit 'iter/sec' -ScriptBlock {
                    Invoke-CpuFloatBenchmark -Iterations $workload.FloatIterations -Repeat $Repeat })) { $benchmarkResults.Add($r) }

        # 3. String Manipulation
        foreach ($r in (Invoke-BenchmarkTest -TestName 'String_Manipulation' -MetricName 'IterationsPerSec' -MetricUnit 'iter/sec' -ScriptBlock {
                    Invoke-StringManipulationBenchmark -Iterations $workload.StringIterations -Repeat $Repeat })) { $benchmarkResults.Add($r) }

        # 4. Hash Aggregate (Single Thread)
        foreach ($r in (Invoke-BenchmarkTest -TestName 'Hash_Aggregate_MAXDOP1' -MetricName 'RowsPerSec' -MetricUnit 'rows/sec' -ScriptBlock {
                    Invoke-HashAggregateBenchmark -RowCount $workload.HashRows -Repeat $Repeat })) { $benchmarkResults.Add($r) }

        # 5. Parallel Query Tests (MAXDOP variations, one batch)
        $parallelNames = @($maxDopList | ForEach-Object { "Parallel_Query_MAXDOP$_" })
        foreach ($r in (Invoke-BenchmarkTest -TestName 'Parallel_Query' -MetricName 'RowsPerSec' -MetricUnit 'rows/sec' -ExpectedTestNames $parallelNames -ScriptBlock {
                    Invoke-ParallelQueryBenchmark -RowCount $workload.ParallelRows -MaxDopList $maxDopList -Repeat $Repeat -ForceParallel $forceParallel })) { $benchmarkResults.Add($r) }

        # 6. Compression Test
        foreach ($r in (Invoke-BenchmarkTest -TestName 'Compression_Test' -MetricName 'ThroughputMBps' -MetricUnit 'MB/s' -ScriptBlock {
                    Invoke-CompressionBenchmark -DataSizeKB $workload.CompressionKB -Passes $workload.CompressionPasses -Repeat $Repeat })) { $benchmarkResults.Add($r) }

        # 7. Memory Bandwidth Test (buffer-pool scan throughput)
        foreach ($r in (Invoke-BenchmarkTest -TestName 'Memory_Bandwidth' -MetricName 'ThroughputMBps' -MetricUnit 'MB/s' -ScriptBlock {
                    Invoke-MemoryBandwidthBenchmark -RowCount $workload.MemoryRows -Passes $workload.MemoryPasses -Repeat $Repeat })) { $benchmarkResults.Add($r) }

        # 8. Sort Benchmark (optional)
        if ($IncludeSortTest) {
            foreach ($r in (Invoke-BenchmarkTest -TestName 'Sort_InMemory' -MetricName 'RowsPerSec' -MetricUnit 'rows/sec' -ScriptBlock {
                        Invoke-SortBenchmark -RowCount $workload.SortRows -Repeat $Repeat })) { $benchmarkResults.Add($r) }
        }

        # 9. Index Seek/Scan Benchmark (optional)
        if ($IncludeIndexTest) {
            foreach ($r in (Invoke-BenchmarkTest -TestName 'Index_SeekScan' -MetricName 'SeeksPerSec' -MetricUnit 'seeks/sec' -ScriptBlock {
                        Invoke-IndexSeekScanBenchmark -RowCount $workload.IndexRows -SeekIterations $workload.SeekIterations -Repeat $Repeat })) { $benchmarkResults.Add($r) }
        }

        # 10. Concurrency Benchmark (optional)
        if ($IncludeConcurrencyTest) {
            $sessionList = Get-ConcurrencySessionList -PhysicalCores $hardwareInfo.PhysicalCores -LogicalCPUs $hardwareInfo.LogicalCPUs
            $concurrencyNames = @($sessionList | ForEach-Object { "CPU_Integer_Concurrent_$($_)Sessions" })
            foreach ($r in (Invoke-BenchmarkTest -TestName 'CPU_Integer_Concurrent' -MetricName 'IterationsPerSec' -MetricUnit 'iter/sec' -ExpectedTestNames $concurrencyNames -ScriptBlock {
                        Invoke-ConcurrencyBenchmark -SessionCounts $sessionList -Iterations $workload.ConcurrencyIterations -Repeat $Repeat })) { $benchmarkResults.Add($r) }
        }

        Write-Host ""
        Write-Host "---------------------------------------------"
    }
    finally {
        # Always save what we have, also after an unexpected error or Ctrl+C.
        if ($benchmarkResults.Count -gt 0) {
            $csvPath = Save-ResultsToCsv -HardwareInfo $hardwareInfo -SqlInfo $sqlInfo -RunContext $runContext `
                                         -BenchmarkResults $benchmarkResults.ToArray() -OutputPath $OutputPath
        }
    }

    Show-BenchmarkSummary -Results $benchmarkResults.ToArray() -Size $size -RepeatCount $Repeat

    $failedCount = @($benchmarkResults | Where-Object { $_.Status -ne 'Success' }).Count
    if ($failedCount -gt 0) {
        Write-BenchmarkLog "Benchmark completed with $failedCount failed test(s); see ErrorMessage in $csvPath" -Level "WARNING"
    }
    else {
        Write-BenchmarkLog "Benchmark completed successfully! Results: $csvPath" -Level "SUCCESS"
    }
    Write-Host ""

    return @{
        HardwareInfo = $hardwareInfo
        SqlInfo      = $sqlInfo
        Results      = $benchmarkResults.ToArray()
        CsvPath      = $csvPath
        RunId        = $runContext.RunId
    }
}

# Execute (the result object is only emitted with -PassThru)
$benchmarkOutput = Start-Benchmark
if ($PassThru) {
    [PSCustomObject]$benchmarkOutput
}

#endregion

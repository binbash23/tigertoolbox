/*
20261225 jens heine <binbash@gmx.net>
AdaptiveIndexDefrag 1.7.5 - Progress Monitor v9
SQL Server 2016
Read-only monitoring
Enter the name of your database and defrag job in the configuration block.
20261227 Patches:
 - Stats/min und ETA nur auf Basis der im aktuellen Lauf gepruefte Statistiken
 - ETA-Obergrenze begrenzt (DATEADD-Overflow)
 - Anzeige auch bei nicht laufendem Job (letzter Lauf)
 - Gesamtzahl Indizes dynamisch aus @dbName, deaktivierte Indizes ausgeschlossen
 - Raten werden bis Ende der jeweiligen Phase berechnet (nicht bis GETDATE())
 - TOP (60) beim Block "Analyse pro Minute"
 - Analysefortschritt zaehlt den gesamten Scan-Zyklus (inkl. abgebrochener Vorlaeufe),
   Rate/ETA nur den aktuellen Lauf; @ScanStartOverride zum manuellen Setzen
 - Version 6: Bezugszeit (@Jetzt) wird nach der Zaehlung der Indizes neu gesetzt
   (die Zaehlung kann Sekunden dauern -> negative Laufzeit/Rate)
 - Version 6: Laufzeit wird nie negativ (Clamp auf 0)
 - Version 6: Rate/ETA erst ab @MinSekRate Sekunden Laufzeit (sonst NULL)
*/

SET NOCOUNT ON;

------------------------------------------------------------
-- CONFIGURATION
------------------------------------------------------------
DECLARE @dbName   NVARCHAR(128) = N'dbo';
DECLARE @JobName  SYSNAME       = N'usp_AdaptiveIndexDefrag_jobname';
DECLARE @table_exclude_stmt NVARCHAR(MAX) = N'SELECT exclude_tablename_prefix FROM [table_exclude_prefixes]';

DECLARE @StartDate        DATETIME;
DECLARE @JobEnde          DATETIME;
DECLARE @JobLaeuft        BIT = 0;
DECLARE @Jetzt            DATETIME;
DECLARE @AgentSessionID   INT;
DECLARE @GesamtIndizes BIGINT;
DECLARE @IndizesVorFilter BIGINT;
DECLARE @IndizesExcluded BIGINT;
DECLARE @sql              NVARCHAR(MAX);

DECLARE @ScanStartOverride DATETIME = NULL;  -- optional: Zyklusbeginn manuell setzen
DECLARE @ScanStart         DATETIME;
DECLARE @MinSekRate        INT = 60;         -- Rate/ETA erst ab dieser Laufzeit (Sekunden)

------------------------------------------------------------
-- DETECT CURRENT SQL AGENT SESSION AND RUNNING JOB
------------------------------------------------------------
SELECT @AgentSessionID = MAX(session_id)
FROM msdb.dbo.syssessions;

SELECT TOP (1)
    @StartDate = ja.start_execution_date
FROM msdb.dbo.sysjobs j
INNER JOIN msdb.dbo.sysjobactivity ja
    ON j.job_id = ja.job_id
WHERE j.name = @JobName
  AND ja.session_id = @AgentSessionID
  AND ja.start_execution_date IS NOT NULL
  AND ja.stop_execution_date IS NULL
ORDER BY ja.start_execution_date DESC;

IF @StartDate IS NOT NULL
    SET @JobLaeuft = 1;

------------------------------------------------------------
-- JOB NOT RUNNING: USE LAST RUN
------------------------------------------------------------
IF @JobLaeuft = 0
BEGIN
    SELECT TOP (1)
        @StartDate = ja.start_execution_date,
        @JobEnde   = ja.stop_execution_date
    FROM msdb.dbo.sysjobs j
    INNER JOIN msdb.dbo.sysjobactivity ja
        ON j.job_id = ja.job_id
    WHERE j.name = @JobName
      AND ja.start_execution_date IS NOT NULL
      AND ja.stop_execution_date IS NOT NULL
    ORDER BY ja.start_execution_date DESC;

    -- Fallback: job history (step_id = 0 is the job outcome row)
    IF @StartDate IS NULL
    BEGIN
        SELECT TOP (1)
            @StartDate = msdb.dbo.agent_datetime(h.run_date, h.run_time),
            @JobEnde   = DATEADD(
                SECOND,
                (h.run_duration / 10000) * 3600
                + ((h.run_duration / 100) % 100) * 60
                + (h.run_duration % 100),
                msdb.dbo.agent_datetime(h.run_date, h.run_time)
            )
        FROM msdb.dbo.sysjobhistory h
        INNER JOIN msdb.dbo.sysjobs j
            ON j.job_id = h.job_id
        WHERE j.name = @JobName
          AND h.step_id = 0
        ORDER BY h.instance_id DESC;
    END;
END;

IF @StartDate IS NULL
BEGIN
    PRINT 'Kein laufender oder frueherer Lauf fuer den Job gefunden: ' + @JobName;
    RETURN;
END;

-- Referenzzeitpunkt: laufender Job = jetzt, sonst Ende des letzten Laufs
SET @Jetzt = CASE
                 WHEN @JobLaeuft = 1 OR @JobEnde IS NULL THEN GETDATE()
                 ELSE @JobEnde
             END;

------------------------------------------------------------
-- SCAN CYCLE START (beruecksichtigt abgebrochene Vorlaeufe)
------------------------------------------------------------
SELECT @ScanStart = MIN(scanDate)
FROM dbo.tbl_AdaptiveIndexDefrag_Working
WHERE dbName = @dbName;

SET @ScanStart = COALESCE(
    @ScanStartOverride,
    CASE WHEN @ScanStart < @StartDate THEN @ScanStart ELSE @StartDate END
);

------------------------------------------------------------
-- TOTAL INDEX COUNT WITH OPTIONAL EXCLUSION SELECT
-- Zaehlt Indexpartitionen, nicht eindeutige Indizes.
-- minPageCount und minFragmentation sind hier nicht beruecksichtigt.
------------------------------------------------------------
IF OBJECT_ID('tempdb..#AID_MonitorExclude') IS NOT NULL DROP TABLE #AID_MonitorExclude;
CREATE TABLE #AID_MonitorExclude(prefix NVARCHAR(256) COLLATE DATABASE_DEFAULT NOT NULL PRIMARY KEY);
IF NULLIF(LTRIM(RTRIM(@table_exclude_stmt)), N'') IS NOT NULL
BEGIN
    IF OBJECT_ID('tempdb..#AID_MonitorRaw') IS NOT NULL DROP TABLE #AID_MonitorRaw;
    CREATE TABLE #AID_MonitorRaw(prefix NVARCHAR(MAX) NULL);
    INSERT INTO #AID_MonitorRaw(prefix) EXEC sys.sp_executesql @table_exclude_stmt;
    IF EXISTS (SELECT 1 FROM #AID_MonitorRaw WHERE LEN(LTRIM(RTRIM(prefix))) > 256)
    BEGIN
        RAISERROR('Exclude prefix exceeds 256 characters.', 16, 1);
        RETURN;
    END;
    INSERT INTO #AID_MonitorExclude(prefix)
    SELECT DISTINCT CONVERT(NVARCHAR(256), LTRIM(RTRIM(prefix))) COLLATE DATABASE_DEFAULT
    FROM #AID_MonitorRaw
    WHERE NULLIF(LTRIM(RTRIM(prefix)), N'') IS NOT NULL;
    DROP TABLE #AID_MonitorRaw;
END;
SET @sql = N'
SELECT @cntAll = COUNT_BIG(*),
       @cntExcluded = COUNT_BIG(CASE WHEN e.prefix IS NOT NULL THEN 1 END)
FROM ' + QUOTENAME(@dbName) + N'.sys.indexes i
INNER JOIN ' + QUOTENAME(@dbName) + N'.sys.partitions p
    ON i.object_id = p.object_id AND i.index_id = p.index_id
INNER JOIN ' + QUOTENAME(@dbName) + N'.sys.tables t
    ON i.object_id = t.object_id
OUTER APPLY
(
    SELECT TOP (1) x.prefix
    FROM #AID_MonitorExclude x
    WHERE LEFT(t.name COLLATE DATABASE_DEFAULT, LEN(x.prefix)) = x.prefix COLLATE DATABASE_DEFAULT
       OR LEFT(i.name COLLATE DATABASE_DEFAULT, LEN(x.prefix)) = x.prefix COLLATE DATABASE_DEFAULT
) e
WHERE t.is_ms_shipped = 0
  AND i.type <> 0
  AND i.is_hypothetical = 0
  AND i.is_disabled = 0;';
EXEC sys.sp_executesql @sql,
    N'@cntAll BIGINT OUTPUT, @cntExcluded BIGINT OUTPUT',
    @cntAll = @IndizesVorFilter OUTPUT,
    @cntExcluded = @IndizesExcluded OUTPUT;
SET @GesamtIndizes = @IndizesVorFilter - @IndizesExcluded;
DROP TABLE #AID_MonitorExclude;

-- Bezugszeit nach der (evtl. langsamen) Zaehlung neu setzen, damit sie nie
-- vor dem Start der Analyse im Log liegt
IF @JobLaeuft = 1 OR @JobEnde IS NULL
    SET @Jetzt = GETDATE();

------------------------------------------------------------
-- JOB INFORMATION
------------------------------------------------------------
SELECT
    @JobName AS JobName,
    @dbName AS Datenbank,
    CASE WHEN @JobLaeuft = 1 THEN 'laeuft' ELSE 'beendet (letzter Lauf)' END AS Status,
    @StartDate AS JobStart,
    CASE WHEN @JobLaeuft = 1 THEN NULL ELSE @JobEnde END AS JobEnde,
    @Jetzt AS Bezugszeit,
    -- Job runtime formatted as hh:mm
    CONCAT(
        DATEDIFF_BIG(SECOND, @StartDate, @Jetzt) / 3600,
        ':',
        RIGHT(
            '00' + CAST(
                (DATEDIFF_BIG(SECOND, @StartDate, @Jetzt) % 3600) / 60
                AS VARCHAR(2)
            ),
            2
        )
    ) AS [JobLaufzeit];

------------------------------------------------------------
-- INDEX ANALYSIS PROGRESS WITH ETA
-- Fortschritt: gesamter Scan-Zyklus (inkl. abgebrochener Vorlaeufe)
-- Rate/ETA:    nur aktueller Lauf
------------------------------------------------------------
;WITH Gesamt AS
(
    SELECT @GesamtIndizes AS GesamtIndizes
),
Analysiert AS
(
    SELECT
        COUNT_BIG(*) AS AnalysierteIndizesGesamt,
        ISNULL(SUM(
            CASE WHEN dateTimeStart >= @StartDate
                 THEN CAST(1 AS BIGINT) ELSE 0 END
        ), 0) AS AnalysierteIndizesLauf,
        MIN(dateTimeStart) AS AnalyseStartZyklus,
        MIN(CASE WHEN dateTimeStart >= @StartDate
                 THEN dateTimeStart END) AS AnalyseStartLauf,
        MAX(dateTimeEnd) AS LetzteAnalyse,
        SUM(CASE WHEN dateTimeEnd IS NULL THEN 1 ELSE 0 END)
            AS LaufendeAnalysen,
        SUM(CASE WHEN errorMessage IS NOT NULL THEN 1 ELSE 0 END)
            AS AnalyseFehler
    FROM dbo.tbl_AdaptiveIndexDefrag_Analysis_log
    WHERE dbName = @dbName
      AND [Operation] = 'Index'
      AND dateTimeStart >= @ScanStart
),
Fortschritt AS
(
    SELECT
        g.GesamtIndizes,
        a.AnalysierteIndizesGesamt,
        a.AnalysierteIndizesLauf,
        a.AnalysierteIndizesGesamt - a.AnalysierteIndizesLauf
            AS AnalysiertVorherigeLaeufe,
        CASE
            WHEN g.GesamtIndizes > a.AnalysierteIndizesGesamt
            THEN g.GesamtIndizes - a.AnalysierteIndizesGesamt
            ELSE 0
        END AS NochOffen,
        a.AnalyseStartZyklus,
        a.AnalyseStartLauf,
        a.LetzteAnalyse,
        a.LaufendeAnalysen,
        a.AnalyseFehler
    FROM Gesamt g
    CROSS JOIN Analysiert a
),
LaufzeitEnde AS
(
    SELECT
        *,
        -- Ende der Messung: bis jetzt, solange noch Indizes offen sind;
        -- sonst bis zur letzten Analyse
        CASE
            WHEN @JobLaeuft = 1 AND NochOffen > 0
            THEN @Jetzt
            ELSE ISNULL(LetzteAnalyse, @Jetzt)
        END AS AnalyseEnde
    FROM Fortschritt
),
Laufzeit AS
(
    SELECT
        *,
        -- Laufzeit des aktuellen Laufs, nie negativ
        CASE
            WHEN AnalyseStartLauf IS NULL THEN NULL
            WHEN AnalyseEnde < AnalyseStartLauf THEN CAST(0 AS BIGINT)
            ELSE DATEDIFF_BIG(SECOND, AnalyseStartLauf, AnalyseEnde)
        END AS LaufzeitSekunden
    FROM LaufzeitEnde
),
ETA AS
(
    SELECT
        *,
        CASE
            WHEN @JobLaeuft = 1
             AND AnalysierteIndizesLauf > 0
             AND LaufzeitSekunden >= @MinSekRate
            THEN CAST(
                NochOffen * LaufzeitSekunden
                / NULLIF(AnalysierteIndizesLauf * 60.0, 0)
                AS BIGINT
            )
        END AS ETAMinuten
    FROM Laufzeit
)
SELECT
    @dbName AS Datenbank,
    @ScanStart AS ScanZyklusStart,
    @IndizesVorFilter AS IndizesVorFilter,
    @IndizesExcluded AS IndizesExcluded,
    GesamtIndizes,
    AnalysierteIndizesGesamt AS AnalysierteIndizes,
    AnalysiertVorherigeLaeufe,
    AnalysierteIndizesLauf,
    NochOffen,
    CAST(
        100.0 * AnalysierteIndizesGesamt
        / NULLIF(GesamtIndizes, 0)
        AS DECIMAL(8,2)
    ) AS FortschrittProzent,
    AnalyseStartZyklus,
    AnalyseStartLauf,
    LetzteAnalyse,
    -- Analysis runtime of current run (hh:mm)
    CASE
        WHEN LaufzeitSekunden IS NOT NULL
        THEN CONCAT(
            LaufzeitSekunden / 3600,
            ':',
            RIGHT(
                '00' + CAST(
                    (LaufzeitSekunden % 3600) / 60
                    AS VARCHAR(2)
                ),
                2
            )
        )
    END AS [AnalyseLaufzeit],
    -- Rate erst ab @MinSekRate Sekunden Laufzeit
    CAST(
        AnalysierteIndizesLauf * 60.0
        / NULLIF(CASE WHEN LaufzeitSekunden >= @MinSekRate
                      THEN LaufzeitSekunden END, 0)
        AS DECIMAL(18,2)
    ) AS IndizesProMinute,
    -- ETA formatted as hh:mm
    CASE
        WHEN ETAMinuten IS NOT NULL
        THEN CONCAT(
            ETAMinuten / 60,
            ':',
            RIGHT(
                '00' + CAST(ETAMinuten % 60 AS VARCHAR(2)),
                2
            )
        )
    END AS [ETA hhmm],
    -- Estimated completion timestamp
    CASE
        WHEN ETAMinuten BETWEEN 0 AND 5000000
        THEN DATEADD(
            MINUTE,
            CAST(ETAMinuten AS INT),
            @Jetzt
        )
    END AS [ETA],
    LaufendeAnalysen,
    AnalyseFehler
FROM ETA;

------------------------------------------------------------
-- INDEX MAINTENANCE PROGRESS
------------------------------------------------------------
SELECT
    dbName AS Datenbank,
    COUNT_BIG(*) AS IndizesGesamt,
    SUM(CASE WHEN defragDate IS NOT NULL THEN 1 ELSE 0 END)
        AS IndizesErledigt,
    SUM(CASE WHEN defragDate IS NULL THEN 1 ELSE 0 END)
        AS IndizesOffen,
    CAST(
        100.0 *
        SUM(CASE WHEN defragDate IS NOT NULL THEN 1 ELSE 0 END)
        / NULLIF(COUNT_BIG(*), 0)
        AS DECIMAL(8,2)
    ) AS FortschrittProzent,
    MIN(scanDate) AS ErsterScan,
    MAX(scanDate) AS LetzterScan
FROM dbo.tbl_AdaptiveIndexDefrag_Working
WHERE dbName = @dbName
GROUP BY dbName;

------------------------------------------------------------
-- STATISTICS MAINTENANCE PROGRESS
------------------------------------------------------------
;WITH StatsProgress AS
(
    SELECT
        dbName,
        COUNT_BIG(*) AS StatistikenGesamt,
        -- gepruefte Statistiken insgesamt (auch aus frueheren Laeufen)
        SUM(
            CASE
                WHEN updateDate IS NOT NULL
                THEN CAST(1 AS BIGINT)
                ELSE 0
            END
        ) AS StatistikenGeprueft,
        -- gepruefte Statistiken im aktuellen/letzten Lauf (fuer Rate und ETA)
        SUM(
            CASE
                WHEN updateDate >= @StartDate
                THEN CAST(1 AS BIGINT)
                ELSE 0
            END
        ) AS StatistikenGeprueftLauf,
        SUM(
            CASE
                WHEN updateDate IS NULL
                THEN CAST(1 AS BIGINT)
                ELSE 0
            END
        ) AS StatistikenOffen,
        MIN(scanDate) AS ErsterScan,
        MAX(scanDate) AS LetzterScan
    FROM dbo.tbl_AdaptiveIndexDefrag_Stats_Working
    WHERE dbName = @dbName
    GROUP BY dbName
),
StatsStart AS
(
    SELECT
        MIN(dateTimeStart) AS StatistikStart,
        MAX(dateTimeEnd)   AS StatistikEnde
    FROM dbo.tbl_AdaptiveIndexDefrag_Stats_log
    WHERE dbName = @dbName
      AND dateTimeStart >= @StartDate
),
StatsEnde AS
(
    SELECT
        p.*,
        s.StatistikStart,
        s.StatistikEnde,
        -- Ende der Messung: bis jetzt, solange Statistiken offen sind;
        -- sonst bis zum letzten Update
        CASE
            WHEN @JobLaeuft = 1 AND p.StatistikenOffen > 0
            THEN @Jetzt
            ELSE ISNULL(s.StatistikEnde, @Jetzt)
        END AS MessEnde
    FROM StatsProgress p
    CROSS JOIN StatsStart s
),
StatsBerechnung AS
(
    SELECT
        *,
        -- Laufzeit der Statistikphase im aktuellen Lauf, nie negativ
        CASE
            WHEN StatistikStart IS NULL THEN NULL
            WHEN MessEnde < StatistikStart THEN CAST(0 AS BIGINT)
            ELSE DATEDIFF_BIG(SECOND, StatistikStart, MessEnde)
        END AS LaufzeitSekunden
    FROM StatsEnde
),
StatsETA AS
(
    SELECT
        *,
        -- Checked statistics per minute (current run only),
        -- erst ab @MinSekRate Sekunden Laufzeit
        CAST(
            StatistikenGeprueftLauf * 60.0
            / NULLIF(CASE WHEN LaufzeitSekunden >= @MinSekRate
                          THEN LaufzeitSekunden END, 0)
            AS DECIMAL(18,2)
        ) AS StatistikenProMinute,
        -- Estimated remaining time in minutes
        CASE
            WHEN @JobLaeuft = 1
             AND StatistikenGeprueftLauf > 0
             AND LaufzeitSekunden >= @MinSekRate
            THEN CAST(
                StatistikenOffen * LaufzeitSekunden
                / NULLIF(StatistikenGeprueftLauf * 60.0, 0)
                AS BIGINT
            )
        END AS ETAMinuten
    FROM StatsBerechnung
)
SELECT
    dbName AS Datenbank,
    StatistikenGesamt,
    StatistikenGeprueft,
    StatistikenOffen,
    CAST(
        100.0 * StatistikenGeprueft
        / NULLIF(StatistikenGesamt, 0)
        AS DECIMAL(8,2)
    ) AS FortschrittProzent,
    ErsterScan,
    LetzterScan,
    StatistikenProMinute,
    -- Estimated remaining time (hh:mm)
    CASE
        WHEN ETAMinuten IS NOT NULL
        THEN CONCAT(
            ETAMinuten / 60,
            ':',
            RIGHT(
                '00' + CAST(
                    ETAMinuten % 60 AS VARCHAR(2)
                ),
                2
            )
        )
    END AS [ETA hhmm],
    -- Estimated completion timestamp
    CASE
        WHEN ETAMinuten BETWEEN 0 AND 5000000
        THEN DATEADD(
            MINUTE,
            CAST(ETAMinuten AS INT),
            @Jetzt
        )
    END AS [ETA]
FROM StatsETA;

------------------------------------------------------------
-- RECENT STATISTICS UPDATES
------------------------------------------------------------
SELECT TOP (20)
    statsUpdate_id,
    dbName,
    objectName,
    statsName,
    dateTimeStart,
    dateTimeEnd,
    CAST(
        DATEDIFF_BIG(
            MILLISECOND,
            dateTimeStart,
            ISNULL(dateTimeEnd, @Jetzt)
        ) / 60000.0
        AS DECIMAL(18,2)
    ) AS DauerMinuten,
    durationSeconds,
    errorMessage
FROM dbo.tbl_AdaptiveIndexDefrag_Stats_log
WHERE dbName = @dbName
  AND dateTimeStart >= @StartDate
ORDER BY statsUpdate_id DESC;

------------------------------------------------------------
-- RECENT INDEX ANALYSIS
------------------------------------------------------------
SELECT TOP (20)
    analysis_id,
    objectName,
    index_or_stat_ID AS IndexID,
    partitionNumber,
    dateTimeStart,
    dateTimeEnd,
    CAST(
        DATEDIFF_BIG(
            MILLISECOND,
            dateTimeStart,
            ISNULL(dateTimeEnd, @Jetzt)
        ) / 60000.0
        AS DECIMAL(18,2)
    ) AS DauerMinuten,
    errorMessage
FROM dbo.tbl_AdaptiveIndexDefrag_Analysis_log
WHERE dbName = @dbName
  AND [Operation] = 'Index'
  AND dateTimeStart >= @StartDate
ORDER BY analysis_id DESC;

------------------------------------------------------------
-- INDEX ANALYSIS PER MINUTE (letzte 60 Minuten mit Aktivitaet, aktueller Lauf)
------------------------------------------------------------
SELECT TOP (60)
    DATEADD(
        MINUTE,
        DATEDIFF(MINUTE, 0, dateTimeStart),
        0
    ) AS AnalyseMinute,
    COUNT_BIG(*) AS AnalysierteIndizes,
    SUM(CASE WHEN errorMessage IS NOT NULL THEN 1 ELSE 0 END)
        AS Fehler
FROM dbo.tbl_AdaptiveIndexDefrag_Analysis_log
WHERE dbName = @dbName
  AND [Operation] = 'Index'
  AND dateTimeStart >= @StartDate
GROUP BY
    DATEADD(
        MINUTE,
        DATEDIFF(MINUTE, 0, dateTimeStart),
        0
    )
ORDER BY AnalyseMinute DESC;

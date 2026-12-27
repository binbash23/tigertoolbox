/*

20261225 jens heine <binbash@gmx.net>
AdaptiveIndexDefrag 1.7.5 - Progress Monitor

SQL Server 2016
Read-only monitoring

Enter the name of your database and defrag job in the configuration block.

*/

SET NOCOUNT ON;

------------------------------------------------------------
-- CONFIGURATION
------------------------------------------------------------

DECLARE @dbName NVARCHAR(128) = N'dbo';
DECLARE @JobName SYSNAME = N'usp_AdaptiveIndexDefrag_job_name';

DECLARE @StartDate DATETIME;
DECLARE @AgentSessionID INT;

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

IF @StartDate IS NULL
BEGIN
    RAISERROR(
        'AdaptiveIndexDefrag job is not currently running.',
        16, 1
    );
    RETURN;
END;

------------------------------------------------------------
-- JOB INFORMATION
------------------------------------------------------------

SELECT
    @JobName AS JobName,
    @dbName AS Datenbank,
    @StartDate AS JobStart,
    GETDATE() AS AktuelleZeit,

    -- Job runtime formatted as hh:mm
    CONCAT(
        DATEDIFF_BIG(SECOND, @StartDate, GETDATE()) / 3600,
        ':',
        RIGHT(
            '00' + CAST(
                (DATEDIFF_BIG(SECOND, @StartDate, GETDATE()) % 3600) / 60
                AS VARCHAR(2)
            ),
            2
        )
    ) AS [JobLaufzeit];

------------------------------------------------------------
-- INDEX ANALYSIS PROGRESS WITH ETA
------------------------------------------------------------

;WITH Gesamt AS
(
    SELECT COUNT_BIG(*) AS GesamtIndizes
    FROM Stoelting.sys.indexes i
    INNER JOIN Stoelting.sys.partitions p
        ON i.object_id = p.object_id
       AND i.index_id = p.index_id
    INNER JOIN Stoelting.sys.tables t
        ON i.object_id = t.object_id
    WHERE t.is_ms_shipped = 0
      AND i.type <> 0
      AND i.is_hypothetical = 0
),
Analysiert AS
(
    SELECT
        COUNT_BIG(*) AS AnalysierteIndizes,
        MIN(dateTimeStart) AS AnalyseStart,
        MAX(dateTimeEnd) AS LetzteAnalyse,
        SUM(CASE WHEN dateTimeEnd IS NULL THEN 1 ELSE 0 END)
            AS LaufendeAnalysen,
        SUM(CASE WHEN errorMessage IS NOT NULL THEN 1 ELSE 0 END)
            AS AnalyseFehler
    FROM dbo.tbl_AdaptiveIndexDefrag_Analysis_log
    WHERE dbName = @dbName
      AND [Operation] = 'Index'
      AND dateTimeStart >= @StartDate
),
Fortschritt AS
(
    SELECT
        g.GesamtIndizes,
        a.AnalysierteIndizes,
        CASE
            WHEN g.GesamtIndizes > a.AnalysierteIndizes
            THEN g.GesamtIndizes - a.AnalysierteIndizes
            ELSE 0
        END AS NochOffen,
        a.AnalyseStart,
        a.LetzteAnalyse,
        a.LaufendeAnalysen,
        a.AnalyseFehler,
        DATEDIFF_BIG(
            SECOND,
            a.AnalyseStart,
            GETDATE()
        ) AS LaufzeitSekunden
    FROM Gesamt g
    CROSS JOIN Analysiert a
),
ETA AS
(
    SELECT
        *,
        CASE
            WHEN AnalysierteIndizes > 0
             AND LaufzeitSekunden > 0
            THEN CAST(
                NochOffen * LaufzeitSekunden
                / NULLIF(AnalysierteIndizes * 60.0, 0)
                AS BIGINT
            )
        END AS ETAMinuten
    FROM Fortschritt
)
SELECT
    @dbName AS Datenbank,
    GesamtIndizes,
    AnalysierteIndizes,
    NochOffen,

    CAST(
        100.0 * AnalysierteIndizes
        / NULLIF(GesamtIndizes, 0)
        AS DECIMAL(8,2)
    ) AS FortschrittProzent,

    AnalyseStart,
    LetzteAnalyse,

    -- Analysis runtime formatted as hh:mm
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

    CAST(
        AnalysierteIndizes * 60.0
        / NULLIF(LaufzeitSekunden, 0)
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
        WHEN ETAMinuten BETWEEN 0 AND 2147483647
        THEN DATEADD(
            MINUTE,
            CAST(ETAMinuten AS INT),
            GETDATE()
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

        SUM(
            CASE
                WHEN updateDate IS NOT NULL
                THEN CAST(1 AS BIGINT)
                ELSE 0
            END
        ) AS StatistikenGeprueft,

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
        MIN(dateTimeStart) AS StatistikStart

    FROM dbo.tbl_AdaptiveIndexDefrag_Stats_log
    WHERE dbName = @dbName
      AND dateTimeStart >= @StartDate
),
StatsBerechnung AS
(
    SELECT
        p.*,
        s.StatistikStart,

        DATEDIFF_BIG(
            SECOND,
            s.StatistikStart,
            GETDATE()
        ) AS LaufzeitSekunden

    FROM StatsProgress p
    CROSS JOIN StatsStart s
),
StatsETA AS
(
    SELECT
        *,

        -- Checked statistics per minute
        CAST(
            StatistikenGeprueft * 60.0
            / NULLIF(LaufzeitSekunden, 0)
            AS DECIMAL(18,2)
        ) AS StatistikenProMinute,

        -- Estimated remaining time in minutes
        CASE
            WHEN StatistikenGeprueft > 0
             AND LaufzeitSekunden > 0
            THEN CAST(
                StatistikenOffen * LaufzeitSekunden
                / NULLIF(StatistikenGeprueft * 60.0, 0)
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
        WHEN ETAMinuten BETWEEN 0 AND 2147483647
        THEN DATEADD(
            MINUTE,
            CAST(ETAMinuten AS INT),
            GETDATE()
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
            ISNULL(dateTimeEnd, GETDATE())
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
            ISNULL(dateTimeEnd, GETDATE())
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
-- INDEX ANALYSIS PER MINUTE
------------------------------------------------------------

SELECT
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

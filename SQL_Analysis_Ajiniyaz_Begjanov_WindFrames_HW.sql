/* =====================================================================
   SQL_Analysis_Ajiniyaz_Begjanov_WindFrames_HW.sql
   Schema: SH (Sales History): sales, customers, channels, times, countries
   DBMS:   PostgreSQL 11+ (GROUPS frames and RANGE with INTERVAL offsets
           are not available in older versions).
   ===================================================================== */


/* =====================================================================
   TASK 1: annual sales 1999-2001 by region and channel with
           % BY CHANNELS, % PREVIOUS PERIOD and % DIFF
   ===================================================================== */

-- Step 1 (CTE channel_sales): total sales per (region, year, channel).
-- Years 1998-2001 are loaded on purpose: 1998 is needed only to get the
-- "previous period" percentage for 1999. The report itself is limited to
-- 1999-2001 in the final SELECT, AFTER the window functions are calculated.
-- If we filtered 1999-2001 here, LAG() would return NULL for 1999.
WITH channel_sales AS (
    SELECT  co.country_region,
            t.calendar_year,
            ch.channel_desc,
            SUM(s.amount_sold) AS amount_sold
    FROM    sh.sales s
    JOIN    sh.times     t  ON t.time_id     = s.time_id
    JOIN    sh.channels  ch ON ch.channel_id = s.channel_id
    JOIN    sh.customers c  ON c.cust_id     = s.cust_id
    JOIN    sh.countries co ON co.country_id = c.country_id
    WHERE   co.country_region IN ('Americas', 'Asia', 'Europe')
    AND     t.calendar_year BETWEEN 1998 AND 2001
    GROUP BY co.country_region, t.calendar_year, ch.channel_desc
),

-- Step 2 (CTE channel_pct): share of each channel in the total sales of its
-- region and year. SUM() OVER (PARTITION BY region, year) without ORDER BY
-- gives the total of the whole partition, so no frame is needed and the
-- channel rows are not collapsed (a GROUP BY would lose the detail rows).
channel_pct AS (
    SELECT  cs.*,
            cs.amount_sold
              / SUM(cs.amount_sold) OVER (PARTITION BY cs.country_region, cs.calendar_year)
              * 100 AS pct_by_channel
    FROM    channel_sales cs
),

-- Step 3 (CTE with_prev): the same percentage for the previous year.
-- LAG() is used instead of a frame like "ROWS BETWEEN 1 PRECEDING AND
-- 1 PRECEDING": it says exactly what we need (the value of the previous row
-- of the same region + channel, ordered by year) and is easier to read.
-- A window function cannot be nested inside another one, so this has to be
-- a separate step after pct_by_channel is calculated.
with_prev AS (
    SELECT  cp.*,
            LAG(cp.pct_by_channel) OVER (PARTITION BY cp.country_region, cp.channel_desc
                                         ORDER BY cp.calendar_year) AS pct_previous
    FROM    channel_pct cp
)

-- Step 4: keep 1999-2001, calculate the difference and format the output.
-- TO_CHAR is applied only here, so calculations use the exact numbers.
-- ORDER BY uses the raw columns (region, year, channel) as required.
SELECT  wp.country_region,
        wp.calendar_year,
        wp.channel_desc,
        TO_CHAR(wp.amount_sold, 'FM999,999,999,990') || ' $'                  AS amount_sold,
        TO_CHAR(wp.pct_by_channel, 'FM990.00') || ' %'                        AS "% BY CHANNELS",
        TO_CHAR(wp.pct_previous, 'FM990.00') || ' %'                          AS "% PREVIOUS PERIOD",
        TO_CHAR(wp.pct_by_channel - wp.pct_previous, 'FM990.00') || ' %'      AS "% DIFF"
FROM    with_prev wp
WHERE   wp.calendar_year BETWEEN 1999 AND 2001
ORDER BY wp.country_region, wp.calendar_year, wp.channel_desc;


/* =====================================================================
   TASK 2: weeks 49-51 of 1999: CUM_SUM per week and CENTERED_3_DAY_AVG
   ===================================================================== */

-- Step 1 (CTE daily_sales): one row per day. Weeks 48 and 52 are loaded too,
-- because the centered average needs neighbours outside the report:
--   * Monday of week 49 needs Saturday and Sunday of week 48;
--   * Sunday of the last day of week 51 needs Monday of week 52.
-- The report is cut to weeks 49-51 only in the final SELECT.
-- The driving table is TIMES with a LEFT JOIN to SALES, so every calendar day
-- has a row (0 if there were no sales). This matters because ROWS frames
-- count physical rows: a missing day would silently shift the window.
WITH daily_sales AS (
    SELECT  t.calendar_week_number,
            t.time_id,
            TRIM(t.day_name)                AS day_name,
            COALESCE(SUM(s.amount_sold), 0) AS sales
    FROM    sh.times t
    LEFT JOIN sh.sales s ON s.time_id = t.time_id
    WHERE   t.calendar_year = 1999
    AND     t.calendar_week_number BETWEEN 48 AND 52
    GROUP BY t.calendar_week_number, t.time_id, t.day_name
),

-- Step 2 (CTE calc): window calculations.
-- * cum_sum: PARTITION BY week restarts the total every week;
--   ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW is a running total.
--   ROWS (not the default RANGE) is used: dates are unique, so there are no
--   peers, and ROWS states the intent explicitly and is cheaper to compute.
-- * centered_3_day_avg: ROWS frames are chosen because there is exactly one
--   row per day (see step 1), so "N rows" = "N days". The window is NOT
--   partitioned by week, so it can reach into the neighbouring week.
--     - Monday : Sat + Sun + Mon + Tue -> 2 PRECEDING .. 1 FOLLOWING
--     - Friday : Thu + Fri + Sat + Sun -> 1 PRECEDING .. 2 FOLLOWING
--     - others : previous + current + next day -> 1 PRECEDING .. 1 FOLLOWING
--   A CASE on the day name picks the frame required for each weekday.
calc AS (
    SELECT  ds.*,
            SUM(ds.sales) OVER (PARTITION BY ds.calendar_week_number
                                ORDER BY ds.time_id
                                ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS cum_sum,
            CASE ds.day_name
                WHEN 'Monday' THEN
                    AVG(ds.sales) OVER (ORDER BY ds.time_id
                                        ROWS BETWEEN 2 PRECEDING AND 1 FOLLOWING)
                WHEN 'Friday' THEN
                    AVG(ds.sales) OVER (ORDER BY ds.time_id
                                        ROWS BETWEEN 1 PRECEDING AND 2 FOLLOWING)
                ELSE
                    AVG(ds.sales) OVER (ORDER BY ds.time_id
                                        ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING)
            END AS centered_3_day_avg
    FROM    daily_sales ds
)

-- Step 3: keep only weeks 49-51 and round to two decimals.
SELECT  c.calendar_week_number,
        c.time_id,
        c.day_name,
        ROUND(c.sales, 2)              AS sales,
        ROUND(c.cum_sum, 2)            AS cum_sum,
        ROUND(c.centered_3_day_avg, 2) AS centered_3_day_avg
FROM    calc c
WHERE   c.calendar_week_number BETWEEN 49 AND 51
ORDER BY c.time_id;


/* =====================================================================
   TASK 3: three examples of frame clauses: ROWS, RANGE, GROUPS
   ===================================================================== */

-- ---------------------------------------------------------------------
-- 3.1 ROWS: 3-month moving average of monthly sales (year 2000)
-- ---------------------------------------------------------------------
-- Why ROWS: the data has exactly one row per month, and the business rule is
-- "the current month and the two months before it" = a fixed number of
-- physical rows. ROWS counts rows regardless of the values in ORDER BY, which
-- is the simplest and most precise way to describe a fixed-size moving window.
-- For the first two months the window is shorter (1 and 2 rows), so the
-- average is built from the months that are available.
WITH monthly_sales AS (
    SELECT  t.calendar_month_desc,
            SUM(s.amount_sold) AS monthly_amount
    FROM    sh.sales s
    JOIN    sh.times t ON t.time_id = s.time_id
    WHERE   t.calendar_year = 2000
    GROUP BY t.calendar_month_desc
)
SELECT  ms.calendar_month_desc,
        ROUND(ms.monthly_amount, 2) AS monthly_amount,
        ROUND(AVG(ms.monthly_amount) OVER (ORDER BY ms.calendar_month_desc
                                           ROWS BETWEEN 2 PRECEDING AND CURRENT ROW), 2) AS moving_avg_3_months
FROM    monthly_sales ms
ORDER BY ms.calendar_month_desc;

-- ---------------------------------------------------------------------
-- 3.2 RANGE: rolling 7-calendar-day sales (December 1999)
-- ---------------------------------------------------------------------
-- Why RANGE: the window is defined by a VALUE distance (the 6 days before the
-- current date plus the current date), not by a number of rows. With RANGE
-- the result stays correct even if some date is missing from the data
-- (a ROWS frame would then reach back further than 7 days), and rows with the
-- same ORDER BY value are treated as peers and included together.
-- Days from 25 Nov are loaded so that the first days of December also have a
-- full 7-day window; they are removed in the final WHERE.
WITH daily_sales AS (
    SELECT  t.time_id,
            SUM(s.amount_sold) AS daily_amount
    FROM    sh.sales s
    JOIN    sh.times t ON t.time_id = s.time_id
    WHERE   t.time_id BETWEEN DATE '1999-11-25' AND DATE '1999-12-31'
    GROUP BY t.time_id
),
rolling AS (
    SELECT  ds.time_id,
            ds.daily_amount,
            SUM(ds.daily_amount) OVER (ORDER BY ds.time_id
                                       RANGE BETWEEN INTERVAL '6 days' PRECEDING
                                                 AND CURRENT ROW) AS rolling_7_day_sales
    FROM    daily_sales ds
)
SELECT  r.time_id,
        ROUND(r.daily_amount, 2)       AS daily_amount,
        ROUND(r.rolling_7_day_sales, 2) AS rolling_7_day_sales
FROM    rolling r
WHERE   r.time_id >= DATE '1999-12-01'
ORDER BY r.time_id;

-- ---------------------------------------------------------------------
-- 3.3 GROUPS: sales of the current and the previous month for each
--     (month, channel) row (year 2000)
-- ---------------------------------------------------------------------
-- Why GROUPS: there are several rows per month (one per channel), and the
-- rule is "the current month and the previous month", i.e. a number of
-- PEER GROUPS (distinct ORDER BY values), not a number of rows.
--   * ROWS would count channel rows, so the window size would depend on how
--     many channels sold in a month and could cut a month in half;
--   * RANGE needs a numeric/interval offset, and calendar_month_desc is text.
-- GROUPS BETWEEN 1 PRECEDING AND CURRENT ROW takes all rows of the current
-- month plus all rows of the previous existing month.
WITH month_channel_sales AS (
    SELECT  t.calendar_month_desc,
            ch.channel_desc,
            SUM(s.amount_sold) AS channel_amount
    FROM    sh.sales s
    JOIN    sh.times    t  ON t.time_id     = s.time_id
    JOIN    sh.channels ch ON ch.channel_id = s.channel_id
    WHERE   t.calendar_year = 2000
    GROUP BY t.calendar_month_desc, ch.channel_desc
)
SELECT  mcs.calendar_month_desc,
        mcs.channel_desc,
        ROUND(mcs.channel_amount, 2) AS channel_amount,
        ROUND(SUM(mcs.channel_amount) OVER (ORDER BY mcs.calendar_month_desc
                                            GROUPS BETWEEN 1 PRECEDING AND CURRENT ROW), 2)
                                     AS current_and_previous_month_total
FROM    month_channel_sales mcs
ORDER BY mcs.calendar_month_desc, mcs.channel_desc;

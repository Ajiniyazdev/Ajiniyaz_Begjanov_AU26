/* =====================================================================
   SQL_Analysis_Ajiniyaz_Begjanov_WindFunc_HW.sql
   Schema: SH (Sales History): sales, customers, channels, products,
           times, countries
   Restriction: window frames (ROWS / RANGE / GROUPS BETWEEN) are not used.
   ===================================================================== */


/* =====================================================================
   TASK 1: top 5 customers per channel + sales_percentage KPI
   ===================================================================== */

-- Step 1 (CTE customer_sales): aggregate sales per customer per channel first.
-- Window functions work on already-aggregated rows, so the totals and ranks
-- are calculated per (channel, customer), not per individual sale row.
WITH customer_sales AS (
    SELECT  ch.channel_desc,
            c.cust_last_name,
            c.cust_first_name,
            c.cust_id,
            SUM(s.amount_sold) AS amount_sold
    FROM    sh.sales s
    JOIN    sh.customers c  ON c.cust_id    = s.cust_id
    JOIN    sh.channels  ch ON ch.channel_id = s.channel_id
    GROUP BY ch.channel_desc, c.cust_id, c.cust_last_name, c.cust_first_name
),

-- Step 2 (CTE ranked): apply window functions.
-- * channel_total: SUM() OVER (PARTITION BY channel) with NO ORDER BY inside
--   the window, so it covers the whole partition (all customers of the channel)
--   without any explicit window frame. It must be calculated BEFORE we filter
--   the top 5, otherwise the percentage would be relative to the top 5 only,
--   not to the total sales of the channel.
-- * rn: ROW_NUMBER() is used instead of RANK() to guarantee exactly 5 rows
--   per channel even when amounts tie (there are ties in the sample data);
--   cust_id is added as a tiebreaker to make the result deterministic.
ranked AS (
    SELECT  cs.*,
            SUM(cs.amount_sold) OVER (PARTITION BY cs.channel_desc) AS channel_total,
            ROW_NUMBER() OVER (PARTITION BY cs.channel_desc
                               ORDER BY cs.amount_sold DESC, cs.cust_id) AS rn
    FROM    customer_sales cs
)

-- Step 3: keep the top 5 per channel and format the output.
-- Formatting is done only here, in the final SELECT, because TO_CHAR returns
-- text and sorting on text would break the numeric order. ORDER BY uses rn
-- (the numeric rank), which gives descending sales within each channel.
SELECT  r.channel_desc,
        r.cust_last_name,
        r.cust_first_name,
        TO_CHAR(r.amount_sold, 'FM9999999990.00')                      AS amount_sold,
        TO_CHAR(r.amount_sold / r.channel_total * 100, 'FM990.0000') || ' %' AS sales_percentage
FROM    ranked r
WHERE   r.rn <= 5
ORDER BY r.channel_desc, r.rn;


/* =====================================================================
   TASK 2: Photo category, Asia region, year 2000: sales by quarter
           + overall total YEAR_SUM
   ===================================================================== */

-- Approach: the report is a pivot with a fixed set of columns (q1..q4), so I
-- use conditional aggregation (SUM(CASE WHEN quarter = N ...)) instead of
-- crosstab():
--   * crosstab() needs the tablefunc extension (CREATE EXTENSION), which may
--     not be available to the reviewer, and requires a hard-coded column
--     definition list anyway;
--   * CASE-based pivot is plain standard SQL and gives the same result.
-- year_sum is calculated directly as SUM(amount_sold) over the whole year
-- (not as q1+q2+q3+q4), so it stays correct when some quarter has no sales
-- (that quarter is NULL and would turn the sum of columns into NULL).
-- Grouping is by prod_id + prod_name so that two different products with the
-- same name are never merged.
SELECT  p.prod_name AS product_name,
        ROUND(SUM(CASE WHEN t.calendar_quarter_number = 1 THEN s.amount_sold END), 2) AS q1,
        ROUND(SUM(CASE WHEN t.calendar_quarter_number = 2 THEN s.amount_sold END), 2) AS q2,
        ROUND(SUM(CASE WHEN t.calendar_quarter_number = 3 THEN s.amount_sold END), 2) AS q3,
        ROUND(SUM(CASE WHEN t.calendar_quarter_number = 4 THEN s.amount_sold END), 2) AS q4,
        ROUND(SUM(s.amount_sold), 2)                                                  AS year_sum
FROM    sh.sales s
JOIN    sh.products  p  ON p.prod_id     = s.prod_id
JOIN    sh.times     t  ON t.time_id     = s.time_id
JOIN    sh.customers c  ON c.cust_id     = s.cust_id
JOIN    sh.countries co ON co.country_id = c.country_id
WHERE   p.prod_category    = 'Photo'
AND     co.country_region  = 'Asia'
AND     t.calendar_year    = 2000
GROUP BY p.prod_id, p.prod_name
ORDER BY year_sum DESC;


/* =====================================================================
   TASK 3: top 300 customers per channel by total sales in 1998, 1999, 2001
   ===================================================================== */

-- Step 1 (CTE channel_customer_sales): filter the three required years and
-- aggregate per (channel, customer). Because the GROUP BY includes the
-- channel, each customer's total contains only purchases made through that
-- channel, so the calculations are separate for every channel.
WITH channel_customer_sales AS (
    SELECT  ch.channel_desc,
            c.cust_id,
            c.cust_last_name,
            c.cust_first_name,
            SUM(s.amount_sold) AS total_sales
    FROM    sh.sales s
    JOIN    sh.times     t  ON t.time_id     = s.time_id
    JOIN    sh.customers c  ON c.cust_id     = s.cust_id
    JOIN    sh.channels  ch ON ch.channel_id = s.channel_id
    WHERE   t.calendar_year IN (1998, 1999, 2001)
    GROUP BY ch.channel_desc, c.cust_id, c.cust_last_name, c.cust_first_name
),

-- Step 2 (CTE ranked): rank customers inside each channel.
-- PARTITION BY channel_desc restarts the ranking for every channel.
-- ROW_NUMBER() guarantees exactly 300 customers per channel even if two
-- customers have equal totals; cust_id is the tiebreaker for a stable result.
-- No window frame is needed because ranking functions ignore frames.
ranked AS (
    SELECT  ccs.*,
            ROW_NUMBER() OVER (PARTITION BY ccs.channel_desc
                               ORDER BY ccs.total_sales DESC, ccs.cust_id) AS rn
    FROM    channel_customer_sales ccs
)

-- Step 3: keep the top 300 and format. TO_CHAR is applied only in the final
-- SELECT so the ordering (by numeric rn) is not affected by text sorting.
SELECT  r.channel_desc,
        r.cust_id,
        r.cust_last_name,
        r.cust_first_name,
        TO_CHAR(r.total_sales, 'FM9999999990.00') AS amount_sold
FROM    ranked r
WHERE   r.rn <= 300
ORDER BY r.channel_desc, r.rn;


/* =====================================================================
   TASK 4: Jan-Mar 2000, Europe and Americas, by month and product category
   ===================================================================== */

-- Approach: one row per (month, category) with a separate column for each
-- region, so I aggregate with GROUP BY and pivot the two regions with
-- SUM(CASE WHEN region = ...).
-- A window function (SUM() OVER (PARTITION BY ...)) would keep every sales
-- row and would need DISTINCT to collapse them, which is slower and less
-- clear than a plain GROUP BY, so it is not used here.
-- COALESCE(..., 0) makes sure a region with no sales in a given month and
-- category shows 0 instead of an empty value.
-- The sales amount is rounded to a whole number with a thousands separator
-- (format of the sample report). TO_CHAR is applied in the SELECT list only;
-- ORDER BY uses the raw columns, so months and categories are sorted
-- alphabetically as required.
SELECT  t.calendar_month_desc,
        p.prod_category,
        TO_CHAR(COALESCE(SUM(CASE WHEN co.country_region = 'Americas' THEN s.amount_sold END), 0),
                'FM999,999,999,990') AS "Americas SALES",
        TO_CHAR(COALESCE(SUM(CASE WHEN co.country_region = 'Europe'   THEN s.amount_sold END), 0),
                'FM999,999,999,990') AS "Europe SALES"
FROM    sh.sales s
JOIN    sh.times     t  ON t.time_id     = s.time_id
JOIN    sh.products  p  ON p.prod_id     = s.prod_id
JOIN    sh.customers c  ON c.cust_id     = s.cust_id
JOIN    sh.countries co ON co.country_id = c.country_id
WHERE   t.calendar_month_desc IN ('2000-01', '2000-02', '2000-03')
AND     co.country_region     IN ('Europe', 'Americas')
GROUP BY t.calendar_month_desc, p.prod_category
ORDER BY t.calendar_month_desc, p.prod_category;

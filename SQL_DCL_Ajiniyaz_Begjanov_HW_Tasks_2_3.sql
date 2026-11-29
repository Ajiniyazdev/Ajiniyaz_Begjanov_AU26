-- ============================================================================
-- SQL_DCL_Ajiniyaz_Begjanov_HW_Tasks_2_3.sql
-- Homework "Creating and managing roles" - Tasks 2 and 3 (database: dvdrental; the script
-- works under any database name, e.g. dvdrental, because it uses current_database())
--
-- Task 2: users, group role, GRANT / REVOKE, personalised client role
-- Task 3: row-level security (RLS) on rental and payment
--
-- HOW TO RUN
--   * Connect to the dvd_rental database as the table owner / superuser (e.g. postgres) and run the
--     WHOLE script in ONE session (psql -d dvd_rental -f this_file.sql, or "Execute script"
--     in DBeaver). It uses session-level settings (dcl.*) to pass ids between steps.
--   * Every "denied" test is wrapped in pg_temp.try_as(), so a permission error is caught
--     and printed as a NOTICE with the real PostgreSQL error message. The script therefore
--     runs end to end without stopping. (In DBeaver the notices are in the Output tab.)
--   * Re-runnable: STEP 0 removes everything this script creates; the temporary rows
--     inserted in Task 2 are deleted at the end of Task 2.
--
-- NOTE ON "WHO AM I": the successful tests switch the session with SET ROLE <name> and then
-- RESET ROLE. This is equivalent to logging in as that user for privilege checks and RLS
-- (current_user changes). A real login check is shown at the very end of the file.
-- ============================================================================


-- ============================================================================
-- STEP 0. Clean slate (makes the script re-runnable) + helper function
-- ============================================================================
-- Policies first (they depend on the helper function created in Task 3).
DROP POLICY IF EXISTS client_own_rentals  ON public.rental;
DROP POLICY IF EXISTS rental_group_all    ON public.rental;
DROP POLICY IF EXISTS client_own_payments ON public.payment;

ALTER TABLE public.rental  DISABLE ROW LEVEL SECURITY;
ALTER TABLE public.payment DISABLE ROW LEVEL SECURITY;

DROP FUNCTION IF EXISTS public.rls_customer_id(text);

-- Remove privileges and the roles themselves (only the roles of this homework).
DO $$
DECLARE
    r text;
BEGIN
    FOREACH r IN ARRAY ARRAY['rentaluser', 'rental', 'client_patricia_johnson'] LOOP
        IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) THEN
            EXECUTE format('DROP OWNED BY %I', r);   -- revokes everything granted to the role in this database
            EXECUTE format('DROP ROLE %I', r);
        END IF;
    END LOOP;
END $$;

-- Helper: run one statement as another role and report ALLOWED / DENIED with the real error text.
-- (Created in the temporary schema: it disappears when the session ends.)
CREATE OR REPLACE FUNCTION pg_temp.try_as(p_role text, p_sql text)
RETURNS void
LANGUAGE plpgsql
AS $f$
BEGIN
    EXECUTE format('SET LOCAL ROLE %I', p_role);
    EXECUTE p_sql;
    RESET ROLE;
    RAISE NOTICE '[%] ALLOWED : %', p_role, p_sql;
EXCEPTION
    WHEN insufficient_privilege THEN          -- SQLSTATE 42501: also used for RLS violations
        RAISE NOTICE '[%] DENIED  : %', p_role, p_sql;
        RAISE NOTICE '            error message -> %', SQLERRM;
END
$f$;


-- ============================================================================
-- TASK 2.1  Create user rentaluser: may connect, nothing else
-- ============================================================================
CREATE ROLE rentaluser LOGIN PASSWORD 'rentalpassword';
-- (PostgreSQL stores only a SCRAM-SHA-256 hash of the password, not the text.)

-- A new role has no privileges of its own, but PUBLIC (= every role) gets some by default:
-- CONNECT/TEMP on the database and USAGE on schema public. CONNECT is granted explicitly
-- so that the requirement "can connect" does not depend on those defaults:
DO $$ BEGIN EXECUTE format('GRANT CONNECT ON DATABASE %I TO rentaluser', current_database()); END $$;
-- (same as: GRANT CONNECT ON DATABASE dvd_rental TO rentaluser; the name is taken from current_database())
GRANT USAGE   ON SCHEMA public       TO rentaluser;   -- needed to even "see" tables in public

-- Hardening so that "no other permissions" is really true: in this database PUBLIC is also
-- allowed to CREATE objects in schema public (default before PostgreSQL 15). Remove that.
REVOKE CREATE ON SCHEMA public FROM PUBLIC;

-- Evidence: rentaluser can connect, but has no table / schema-create rights
SELECT has_database_privilege('rentaluser', current_database(), 'CONNECT') AS can_connect,
       has_schema_privilege  ('rentaluser', 'public',         'CREATE')  AS can_create_in_public,
       has_table_privilege   ('rentaluser', 'public.customer','SELECT')  AS can_select_customer,
       has_table_privilege   ('rentaluser', 'public.rental',  'SELECT')  AS can_select_rental;
-- expected: true | false | false | false

-- Denied access (no privilege on the table yet):
SELECT pg_temp.try_as('rentaluser', 'SELECT * FROM public.customer');
SELECT pg_temp.try_as('rentaluser', 'CREATE TABLE public.dcl_probe (x int)');


-- ============================================================================
-- TASK 2.2  Grant SELECT on customer to rentaluser and check it
-- ============================================================================
GRANT SELECT ON public.customer TO rentaluser;

SET ROLE rentaluser;
SELECT current_user AS acting_as;
SELECT * FROM public.customer ORDER BY customer_id;       -- select all customers: works now
RESET ROLE;

-- Other tables are still closed (the privilege was granted on customer only):
SELECT pg_temp.try_as('rentaluser', 'SELECT * FROM public.payment');
SELECT pg_temp.try_as('rentaluser', 'SELECT * FROM public.rental');
-- Writing to customer is closed as well (only SELECT was granted):
SELECT pg_temp.try_as('rentaluser', 'DELETE FROM public.customer WHERE customer_id = -1');


-- ============================================================================
-- TASK 2.3  Group role "rental"; put rentaluser into it
-- ============================================================================
-- A "group" in PostgreSQL is simply a role that other roles are members of.
-- NOLOGIN: nobody can log in as the group itself, it only carries privileges.
CREATE ROLE rental NOLOGIN;
GRANT rental TO rentaluser;       -- rentaluser now INHERITs everything granted to "rental"

SELECT g.rolname AS group_role, m.rolname AS member,
       pg_has_role(m.oid, g.oid, 'USAGE') AS member_inherits_group_privileges
FROM   pg_auth_members am
JOIN   pg_roles g ON g.oid = am.roleid
JOIN   pg_roles m ON m.oid = am.member
WHERE  g.rolname = 'rental';


-- ============================================================================
-- TASK 2.4  Group rental gets INSERT and UPDATE on rental; use them as rentaluser
-- ============================================================================
-- Test data is chosen dynamically (no hard-coded ids): an inventory item, a customer and a
-- staff member for the new row, and one existing rental to update.
SELECT set_config('dcl.rental_date',  clock_timestamp()::text,                               false),
       set_config('dcl.inventory_id', (SELECT min(inventory_id) FROM public.inventory)::text, false),
       set_config('dcl.customer_id',  (SELECT max(customer_id)  FROM public.customer)::text,  false),
       set_config('dcl.staff_id',     (SELECT min(staff_id)     FROM public.staff)::text,     false),
       set_config('dcl.upd_rental_id',
                  (SELECT min(rental_id) FROM public.rental WHERE return_date IS NOT NULL)::text, false),
       set_config('dcl.upd_old_return',
                  (SELECT return_date::text FROM public.rental
                   WHERE rental_id = (SELECT min(rental_id) FROM public.rental WHERE return_date IS NOT NULL)), false);

-- (a) Before the GRANT: denied
SELECT pg_temp.try_as('rentaluser',
  $q$INSERT INTO public.rental (rental_date, inventory_id, customer_id, staff_id)
     VALUES (current_setting('dcl.rental_date')::timestamp, current_setting('dcl.inventory_id')::int,
             current_setting('dcl.customer_id')::int, current_setting('dcl.staff_id')::int)$q$);

-- (b) The grant (to the GROUP, not to the user)
GRANT INSERT, UPDATE ON public.rental TO rental;

-- (c) rental_id is filled from a sequence (serial), so INSERT also needs USAGE on that sequence.
--     Without it the INSERT still fails, now with a different message:
SELECT pg_temp.try_as('rentaluser',
  $q$INSERT INTO public.rental (rental_date, inventory_id, customer_id, staff_id)
     VALUES (current_setting('dcl.rental_date')::timestamp, current_setting('dcl.inventory_id')::int,
             current_setting('dcl.customer_id')::int, current_setting('dcl.staff_id')::int)$q$);

-- The sequence is found through the column default (nextval('...')); this also works when the
-- sequence is not "owned by" the column, where pg_get_serial_sequence() would return NULL.
DO $$
DECLARE
    v_seq regclass;
BEGIN
    SELECT substring(pg_get_expr(d.adbin, d.adrelid) FROM 'nextval\(''(.+)''::regclass\)')::regclass
    INTO   v_seq
    FROM   pg_attrdef d
    JOIN   pg_attribute a ON a.attrelid = d.adrelid AND a.attnum = d.adnum
    WHERE  d.adrelid = 'public.rental'::regclass AND a.attname = 'rental_id';
    IF v_seq IS NULL THEN
        RAISE NOTICE 'rental_id has no sequence default (identity column?) - nothing to grant';
    ELSE
        EXECUTE format('GRANT USAGE ON SEQUENCE %s TO rental', v_seq);
        RAISE NOTICE 'Granted USAGE on sequence % to group rental', v_seq;
    END IF;
END $$;

-- (d) Insert a new row as rentaluser - works now
SET ROLE rentaluser;
SELECT current_user AS acting_as;
INSERT INTO public.rental (rental_date, inventory_id, customer_id, staff_id)
VALUES (current_setting('dcl.rental_date')::timestamp, current_setting('dcl.inventory_id')::int,
        current_setting('dcl.customer_id')::int, current_setting('dcl.staff_id')::int);
RESET ROLE;

-- The new row, as seen by the owner (rentaluser cannot read rental yet - no SELECT):
SELECT * FROM public.rental
WHERE  rental_date = current_setting('dcl.rental_date')::timestamp
  AND  inventory_id = current_setting('dcl.inventory_id')::int
  AND  customer_id  = current_setting('dcl.customer_id')::int;

-- (e) Update an existing row. UPDATE ... WHERE reads the column rental_id, which needs SELECT,
--     so with INSERT/UPDATE only it is denied:
SELECT pg_temp.try_as('rentaluser',
  $q$UPDATE public.rental SET return_date = return_date + interval '1 hour'
     WHERE rental_id = current_setting('dcl.upd_rental_id')::int$q$);

--     Minimal fix: also give the group SELECT on rental (needed to locate the row to update).
GRANT SELECT ON public.rental TO rental;

SET ROLE rentaluser;
UPDATE public.rental
SET    return_date = return_date + interval '1 hour'
WHERE  rental_id = current_setting('dcl.upd_rental_id')::int;
SELECT rental_id, rental_date, return_date AS return_date_after_update,
       current_setting('dcl.upd_old_return') AS return_date_before_update
FROM   public.rental
WHERE  rental_id = current_setting('dcl.upd_rental_id')::int;
RESET ROLE;


-- ============================================================================
-- TASK 2.5  Revoke INSERT from the group; the insert must now be denied
-- ============================================================================
REVOKE INSERT ON public.rental FROM rental;

-- Same values as before: only the privilege has changed.
SELECT pg_temp.try_as('rentaluser',
  $q$INSERT INTO public.rental (rental_date, inventory_id, customer_id, staff_id)
     VALUES (current_setting('dcl.rental_date')::timestamp, current_setting('dcl.inventory_id')::int,
             current_setting('dcl.customer_id')::int, current_setting('dcl.staff_id')::int)$q$);

-- Only INSERT was revoked: UPDATE (and SELECT) through the group still work
SELECT pg_temp.try_as('rentaluser',
  $q$UPDATE public.rental SET return_date = return_date
     WHERE rental_id = current_setting('dcl.upd_rental_id')::int$q$);

-- Privileges of the group on rental after the REVOKE (from the catalog):
SELECT grantee, privilege_type
FROM   information_schema.role_table_grants
WHERE  table_schema = 'public' AND table_name = 'rental' AND grantee = 'rental'
ORDER  BY privilege_type;

-- Clean up the data touched by the demonstration (as owner), so the table is as before.
-- (last_update of the updated row is maintained by the table's own trigger and cannot be restored.)
DELETE FROM public.rental
WHERE  rental_date  = current_setting('dcl.rental_date')::timestamp
  AND  inventory_id = current_setting('dcl.inventory_id')::int
  AND  customer_id  = current_setting('dcl.customer_id')::int;
UPDATE public.rental
SET    return_date = current_setting('dcl.upd_old_return')::timestamptz
WHERE  rental_id   = current_setting('dcl.upd_rental_id')::int;


-- ============================================================================
-- TASK 2.6  Personalised role client_{first_name}_{last_name}
-- ============================================================================
-- Candidate customers with BOTH rental and payment history (query used to choose one):
SELECT c.customer_id, c.first_name, c.last_name,
       (SELECT count(*) FROM public.rental  r WHERE r.customer_id = c.customer_id) AS rentals,
       (SELECT count(*) FROM public.payment p WHERE p.customer_id = c.customer_id) AS payments
FROM   public.customer c
WHERE  EXISTS (SELECT 1 FROM public.rental  r WHERE r.customer_id = c.customer_id)
  AND  EXISTS (SELECT 1 FROM public.payment p WHERE p.customer_id = c.customer_id)
ORDER  BY c.customer_id
LIMIT  5;

-- Chosen customer: PATRICIA JOHNSON. Fail early if she does not exist or has an empty history.
DO $$
DECLARE
    v_id integer; v_rentals bigint; v_payments bigint;
BEGIN
    SELECT customer_id INTO v_id
    FROM   public.customer
    WHERE  upper(first_name) = 'PATRICIA' AND upper(last_name) = 'JOHNSON'
    ORDER  BY customer_id LIMIT 1;
    IF v_id IS NULL THEN
        RAISE EXCEPTION 'Customer Patricia Johnson not found - pick another customer from the query above and rename the role';
    END IF;
    SELECT count(*) INTO v_rentals  FROM public.rental  WHERE customer_id = v_id;
    SELECT count(*) INTO v_payments FROM public.payment WHERE customer_id = v_id;
    IF v_rentals = 0 OR v_payments = 0 THEN
        RAISE EXCEPTION 'Customer % has no rental (%) or payment (%) history', v_id, v_rentals, v_payments;
    END IF;
    RAISE NOTICE 'Customer Patricia Johnson: customer_id=%, rentals=%, payments=%', v_id, v_rentals, v_payments;
END $$;

-- Naming rule: client_ + first_name + _ + last_name in lower case
CREATE ROLE client_patricia_johnson LOGIN PASSWORD 'clientpassword';
DO $$ BEGIN EXECUTE format('GRANT CONNECT ON DATABASE %I TO client_patricia_johnson', current_database()); END $$;
GRANT USAGE   ON SCHEMA public       TO client_patricia_johnson;

-- The role maps to exactly one customer through its name:
SELECT customer_id, first_name, last_name
FROM   public.customer
WHERE  lower('client_' || first_name || '_' || last_name) = 'client_patricia_johnson';


-- ============================================================================
-- TASK 3  Row-level security: the client sees only his own rows in rental and payment
-- ============================================================================
-- Documentation: https://www.postgresql.org/docs/current/ddl-rowsecurity.html

-- 3.1  The client needs table privileges first (RLS only FILTERS rows, it never grants access):
GRANT SELECT ON public.rental, public.payment TO client_patricia_johnson;

-- 3.2  BEFORE enabling RLS the client reads everybody's data (this is the problem to fix):
SET ROLE client_patricia_johnson;
SELECT current_user AS acting_as,
       (SELECT count(*) FROM public.rental)  AS visible_rentals,
       (SELECT count(*) FROM public.payment) AS visible_payments;
RESET ROLE;

-- 3.3  Helper that maps the login name to the customer id.
--      Why a function: a policy expression runs with the privileges of the CALLER, and the
--      client has no right to read table customer. SECURITY DEFINER lets the function read it
--      for him, while the client still cannot query customer directly.
--      current_user is passed IN as an argument, because inside SECURITY DEFINER code
--      current_user is the function owner, not the caller.
CREATE FUNCTION public.rls_customer_id(p_role text)
RETURNS integer
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp            -- mandatory hardening for SECURITY DEFINER functions
AS $f$
    SELECT c.customer_id
    FROM   public.customer c
    WHERE  lower('client_' || c.first_name || '_' || c.last_name) = p_role
    ORDER  BY c.customer_id
    LIMIT  1;                                -- homonyms would need a unique login-to-customer mapping
$f$;

REVOKE ALL     ON FUNCTION public.rls_customer_id(text) FROM PUBLIC;   -- functions are executable by PUBLIC by default
GRANT  EXECUTE ON FUNCTION public.rls_customer_id(text) TO client_patricia_johnson;

-- 3.4  Enable RLS and create the policies
ALTER TABLE public.rental  ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.payment ENABLE ROW LEVEL SECURITY;   -- payment is partitioned: the policy on the parent covers all partitions

CREATE POLICY client_own_rentals ON public.rental
    FOR SELECT TO client_patricia_johnson
    USING (customer_id = (SELECT public.rls_customer_id(current_user::text)));

CREATE POLICY client_own_payments ON public.payment
    FOR SELECT TO client_patricia_johnson
    USING (customer_id = (SELECT public.rls_customer_id(current_user::text)));

-- With RLS enabled, a role that has NO matching policy sees zero rows ("default deny").
-- The staff group from Task 2 must keep working on rental, so it gets its own policy:
CREATE POLICY rental_group_all ON public.rental
    FOR ALL TO rental
    USING (true) WITH CHECK (true);

-- 3.5  Tests as the client -------------------------------------------------------------

-- (a) Only own data: counts equal the client's own history, one single customer_id
SET ROLE client_patricia_johnson;
SELECT current_user AS acting_as,
       (SELECT count(*) FROM public.rental)  AS visible_rentals,
       (SELECT count(*) FROM public.payment) AS visible_payments;

SELECT 'rental'  AS tbl, customer_id, count(*) AS rows_seen FROM public.rental  GROUP BY customer_id
UNION ALL
SELECT 'payment' AS tbl, customer_id, count(*) AS rows_seen FROM public.payment GROUP BY customer_id;

SELECT rental_id, rental_date, inventory_id, return_date
FROM   public.rental
ORDER  BY rental_date DESC
LIMIT  5;                                                      -- own rentals, newest first

-- (b) Other customers' rows: ZERO ROWS (filtered silently, no error)
SELECT count(*) AS others_rentals_visible
FROM   public.rental
WHERE  customer_id <> (SELECT public.rls_customer_id(current_user::text));      -- expected 0

SELECT count(*) AS others_payments_visible
FROM   public.payment
WHERE  customer_id <> (SELECT public.rls_customer_id(current_user::text));      -- expected 0
RESET ROLE;

-- (c) Ask for one specific rental / payment that belongs to ANOTHER customer: zero rows
SELECT set_config('dcl.other_rental_id',
         (SELECT min(rental_id)  FROM public.rental  WHERE customer_id <> public.rls_customer_id('client_patricia_johnson'))::text, false),
       set_config('dcl.other_payment_id',
         (SELECT min(payment_id) FROM public.payment WHERE customer_id <> public.rls_customer_id('client_patricia_johnson'))::text, false);

SET ROLE client_patricia_johnson;
SELECT count(*) AS foreign_rental_rows
FROM   public.rental  WHERE rental_id  = current_setting('dcl.other_rental_id')::int;    -- expected 0
SELECT count(*) AS foreign_payment_rows
FROM   public.payment WHERE payment_id = current_setting('dcl.other_payment_id')::int;   -- expected 0
RESET ROLE;

-- (d) Statements that are refused with an ERROR (privileges, checked before RLS):
SELECT pg_temp.try_as('client_patricia_johnson', 'SELECT * FROM public.customer');
SELECT pg_temp.try_as('client_patricia_johnson',
  $q$INSERT INTO public.rental (rental_date, inventory_id, customer_id, staff_id)
     VALUES (now(), 1, 1, 1)$q$);
SELECT pg_temp.try_as('client_patricia_johnson', 'UPDATE public.rental SET return_date = now()');
SELECT pg_temp.try_as('client_patricia_johnson', 'DELETE FROM public.payment');

-- A single partition is not readable directly (no privilege on it), so RLS cannot be bypassed that way:
DO $$
DECLARE
    v_part regclass;
BEGIN
    SELECT inhrelid::regclass INTO v_part
    FROM   pg_inherits WHERE inhparent = 'public.payment'::regclass
    ORDER  BY inhrelid::regclass::text LIMIT 1;
    IF v_part IS NULL THEN
        RAISE NOTICE 'payment is not partitioned in this database - partition test skipped';
    ELSE
        PERFORM pg_temp.try_as('client_patricia_johnson', format('SELECT * FROM %s', v_part));
    END IF;
END $$;

-- 3.6  Staff group is not broken by RLS (policy rental_group_all):
SELECT pg_temp.try_as('rentaluser', 'SELECT count(*) FROM public.rental');
SET ROLE rentaluser;
SELECT current_user AS acting_as, count(*) AS rentals_visible_to_staff_group FROM public.rental;
RESET ROLE;

-- 3.7  The owner / superuser is not subject to RLS (unless FORCE ROW LEVEL SECURITY is set):
SELECT current_user AS acting_as,
       (SELECT count(*) FROM public.rental)  AS all_rentals,
       (SELECT count(*) FROM public.payment) AS all_payments;

-- 3.8  Overview of what is configured
SELECT c.relname, c.relrowsecurity AS rls_enabled, c.relforcerowsecurity AS rls_forced
FROM   pg_class c
WHERE  c.oid IN ('public.rental'::regclass, 'public.payment'::regclass)
ORDER  BY c.relname;

SELECT tablename, policyname, cmd, roles, qual AS using_expression, with_check
FROM   pg_policies
WHERE  schemaname = 'public' AND tablename IN ('rental', 'payment')
ORDER  BY tablename, policyname;


-- ============================================================================
-- REAL LOGIN CHECK (run in a shell, not in this script; pg_hba.conf must allow password login)
--   PGPASSWORD=rentalpassword psql -h localhost -U rentaluser         -d dvd_rental -c "SELECT count(*) FROM customer"
--   PGPASSWORD=clientpassword psql -h localhost -U client_patricia_johnson  -d dvd_rental -c "SELECT count(*) FROM rental"
--   PGPASSWORD=clientpassword psql -h localhost -U client_patricia_johnson  -d dvd_rental -c "SELECT count(*) FROM customer"   -- ERROR: permission denied
-- ============================================================================


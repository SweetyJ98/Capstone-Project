-- =====================================================================
-- 00  DATA CLEANING + BASE VIEW  (run once before Q1-Q10)
-- =====================================================================
-- Cleaning steps (also shown on slide 2 of the PPT):
--  1. issue_date ("June 2013") -> DATE (first of month)   [issue_d "Jun-13" is the short form]
--  2. issue_year DOUBLE -> INT
--  3. term " 36 months" (has a leading space) -> TRIM -> 36 (INT months)
--  4. type: INDIVIDUAL/Individual -> 'Individual'; JOINT/Joint App -> 'Joint'; DIRECT_PAY -> 'Direct Pay'
--  5. state_region.csv has a repeated header row inside the data -> dropped at load (51 real rows = 50 states + DC)
--  6. notes is constant ('desc') -> not carried into the clean table
--  7. customer_id / loan joins verified: 270,299 loans <-> 270,299 customers, 0 orphans

DROP TABLE IF EXISTS loan_c;
CREATE TABLE loan_c AS
SELECT  loan_id, customer_id, loan_status, loan_amount, funded_amount, state,
        CAST(SUBSTRING_INDEX(TRIM(term),' ',1) AS UNSIGNED)               AS term_m,
        int_rate, installment, grade,
        STR_TO_DATE(CONCAT('01 ',issue_date),'%d %M %Y')              AS issue_dt,
        CAST(issue_year AS UNSIGNED)                                  AS issue_year,
        CASE UPPER(type) WHEN 'INDIVIDUAL' THEN 'Individual'
                         WHEN 'JOINT' THEN 'Joint' WHEN 'JOINT APP' THEN 'Joint'
                         WHEN 'DIRECT_PAY' THEN 'Direct Pay' END      AS loan_type,
        purpose
FROM loan;
ALTER TABLE loan_c ADD PRIMARY KEY(loan_id), ADD INDEX(customer_id), ADD INDEX(state), ADD INDEX(grade);

-- Base view: JOIN loan_c + customer + state_region and add every KEY METRIC definition
DROP VIEW IF EXISTS v_base;
CREATE VIEW v_base AS
SELECT  l.*, c.annual_inc, c.home_ownership, c.verification_status, c.emp_length,
        r.region, r.subregion,
        (l.loan_status IN ('Charged Off','Default'))                                     AS is_bad,
        (l.loan_status IN ('Fully Paid','Charged Off','Default'))                        AS is_resolved,
        (l.loan_status IN ('In Grace Period','Late (16-30 days)','Late (31-120 days)'))  AS is_delinq,
        (l.loan_status IN ('Late (31-120 days)','Default','Charged Off'))                AS is_npl,
        l.installment*12/NULLIF(c.annual_inc,0)                                          AS pti,
        l.installment*l.term_m - l.funded_amount                                         AS sched_interest,
        CASE WHEN c.annual_inc <  45000 THEN '1. <45k'
             WHEN c.annual_inc <  60000 THEN '2. 45-60k'
             WHEN c.annual_inc <  75000 THEN '3. 60-75k'
             WHEN c.annual_inc < 100000 THEN '4. 75-100k'
             ELSE '5. 100k+' END                                                         AS income_band
FROM loan_c l
JOIN customer c      ON c.customer_id = l.customer_id
JOIN state_region r  ON r.state       = l.state;

-- Proof that helper files can be rebuilt from main tables
SELECT 'loan_count_by_year rebuild' AS check_name, issue_year, COUNT(*) AS loan_count
FROM loan_c GROUP BY issue_year ORDER BY issue_year;

-- Proof that loan_with_region can be rebuilt from loan + state_region
-- (the helper file has 270,299 rows; loan_id, loan_amount and region match row for row)
SELECT r.region, COUNT(*) AS loans, ROUND(SUM(l.loan_amount)) AS total_loan_amount
FROM loan_c l JOIN state_region r ON r.state = l.state
GROUP BY r.region ORDER BY r.region;
-- =====================================================================
-- GOLDMAN SACHS CONSUMER FINANCE - CAPSTONE PART 1 : 10 BUSINESS QUESTIONS
-- Run sql/00_cleaning.sql first (creates loan_c and v_base).
-- Bad-loan rate (headline) = bad / RESOLVED loans. Rates are decimals.
-- Result sets are tagged  -- ##Qn.k  so the runner can export each one.
-- =====================================================================

-- ##Q1 Customer demographics by region: customers, avg income, prime (A-B) & sub-prime (E-G) share, ranked by prime share
SELECT  r.region,
        COUNT(DISTINCT c.customer_id)                                   AS unique_customers,
        ROUND(AVG(c.annual_inc),0)                                      AS avg_annual_income,
        ROUND(100*AVG(l.grade IN ('A','B')),2)                          AS prime_share_pct,
        ROUND(100*AVG(l.grade IN ('E','F','G')),2)                      AS subprime_share_pct,
        RANK() OVER (ORDER BY AVG(l.grade IN ('A','B')) DESC)           AS prime_rank
FROM loan_c l
JOIN customer c      ON c.customer_id = l.customer_id
JOIN state_region r  ON r.state = l.state
GROUP BY r.region
ORDER BY prime_rank;

-- ##Q2.1 Portfolio health: count and % of loans in each loan_status
SELECT  loan_status,
        COUNT(*)                                               AS loans,
        ROUND(100*COUNT(*)/SUM(COUNT(*)) OVER (),2)            AS pct_of_loans
FROM loan_c
GROUP BY loan_status
ORDER BY loans DESC;

-- ##Q2.2 Bad-loan rate on ALL loans vs on RESOLVED loans
SELECT  COUNT(*)                                                                      AS all_loans,
        SUM(is_bad)                                                                   AS bad_loans,
        SUM(is_resolved)                                                              AS resolved_loans,
        ROUND(100*SUM(is_bad)/COUNT(*),2)                                             AS bad_rate_all_loans_pct,
        ROUND(100*SUM(is_bad)/SUM(is_resolved),2)                                     AS bad_rate_resolved_pct
FROM v_base;
-- Why they differ: 170,461 loans (63%) are still Current, so their outcome is unknown. They sit in the
-- denominator of the all-loans rate but cannot yet be bad, which dilutes it. The resolved base only counts finished loans.

-- ##Q3.1 High-risk loan identification: CASE rule, then does it separate risk?
-- High   = grade E-G AND (income < 45k OR loan > 20,000 OR PTI > 15%)
-- Medium = grade E-G (any other) OR (income < 45k AND (loan > 20,000 OR PTI > 15%))
-- Low    = everything else
WITH f AS (
  SELECT *,
    CASE WHEN grade IN ('E','F','G') AND (income_band='1. <45k' OR loan_amount>20000 OR pti>0.15) THEN 'High'
         WHEN grade IN ('E','F','G') OR (income_band='1. <45k' AND (loan_amount>20000 OR pti>0.15)) THEN 'Medium'
         ELSE 'Low' END AS risk_flag
  FROM v_base)
SELECT  risk_flag,
        COUNT(*)                                          AS loans,
        ROUND(SUM(funded_amount))                         AS total_funded,
        SUM(is_resolved)                                  AS resolved_loans,
        ROUND(100*SUM(is_bad)/SUM(is_resolved),2)         AS bad_rate_resolved_pct
FROM f
GROUP BY risk_flag
ORDER BY FIELD(risk_flag,'High','Medium','Low');

-- ##Q4.1 Loan performance by state (>= 500 loans): 5 lowest and 5 highest bad-loan rate
WITH s AS (
  SELECT state, COUNT(*) AS loans, SUM(is_resolved) AS resolved,
         ROUND(100*SUM(is_bad)/SUM(is_resolved),2) AS bad_rate_pct,
         ROUND(AVG(loan_amount)) AS avg_loan, ROUND(100*AVG(int_rate),2) AS avg_int_rate_pct
  FROM v_base GROUP BY state HAVING COUNT(*) >= 500),
r AS (
  SELECT s.*, ROW_NUMBER() OVER (ORDER BY bad_rate_pct ASC)  AS lo_rank,
              ROW_NUMBER() OVER (ORDER BY bad_rate_pct DESC) AS hi_rank FROM s)
SELECT CASE WHEN lo_rank<=5 THEN 'Lowest 5' ELSE 'Highest 5' END AS grp,
       state, loans, resolved, bad_rate_pct, avg_loan, avg_int_rate_pct
FROM r WHERE lo_rank<=5 OR hi_rank<=5
ORDER BY grp DESC, bad_rate_pct;

-- ##Q4.2 Are riskier states charged more? Average of the two groups
WITH s AS (
  SELECT state, SUM(is_bad)/SUM(is_resolved) AS br, AVG(loan_amount) AS avg_loan, AVG(int_rate) AS avg_rate
  FROM v_base GROUP BY state HAVING COUNT(*) >= 500),
r AS (SELECT s.*, ROW_NUMBER() OVER (ORDER BY br) lo, ROW_NUMBER() OVER (ORDER BY br DESC) hi FROM s)
SELECT CASE WHEN lo<=5 THEN 'Lowest 5 states' ELSE 'Highest 5 states' END AS grp,
       ROUND(100*AVG(br),2) AS avg_bad_rate_pct, ROUND(AVG(avg_loan)) AS avg_loan_amount,
       ROUND(100*AVG(avg_rate),2) AS avg_int_rate_pct
FROM r WHERE lo<=5 OR hi<=5 GROUP BY grp;

-- ##Q5.1 Yearly loan growth with YoY % (LAG)
WITH y AS (SELECT issue_year, COUNT(*) AS total_loans, ROUND(SUM(funded_amount)) AS funded FROM loan_c GROUP BY issue_year)
SELECT issue_year, total_loans, funded,
       ROUND(100*(total_loans/LAG(total_loans) OVER (ORDER BY issue_year)-1),1) AS loans_yoy_pct,
       ROUND(100*(funded/LAG(funded) OVER (ORDER BY issue_year)-1),1)           AS funded_yoy_pct
FROM y ORDER BY issue_year;

-- ##Q5.2 Fastest-growing purposes by funded amount, 2015 -> 2019
WITH p AS (
  SELECT purpose,
         SUM(CASE WHEN issue_year=2015 THEN funded_amount END) AS f2015,
         SUM(CASE WHEN issue_year=2019 THEN funded_amount END) AS f2019
  FROM loan_c GROUP BY purpose)
SELECT purpose, ROUND(f2015) AS funded_2015, ROUND(f2019) AS funded_2019,
       ROUND(f2019-f2015) AS abs_growth,
       ROUND(100*(f2019/f2015-1),1) AS growth_pct,
       ROUND(100*(POWER(f2019/f2015,1/4)-1),1) AS cagr_pct
FROM p WHERE f2015 IS NOT NULL
ORDER BY growth_pct DESC;

-- ##Q6.1 Borrower profile by home ownership
SELECT home_ownership, COUNT(*) AS loans, ROUND(AVG(loan_amount)) AS avg_loan,
       ROUND(100*SUM(loan_status='Fully Paid')/SUM(is_resolved),2) AS repayment_rate_pct,
       ROUND(100*SUM(is_bad)/SUM(is_resolved),2)                   AS bad_rate_pct
FROM v_base GROUP BY home_ownership ORDER BY loans DESC;

-- ##Q6.2 Borrower profile by verification status
SELECT verification_status, COUNT(*) AS loans, ROUND(AVG(loan_amount)) AS avg_loan,
       ROUND(100*SUM(loan_status='Fully Paid')/SUM(is_resolved),2) AS repayment_rate_pct,
       ROUND(100*SUM(is_bad)/SUM(is_resolved),2)                   AS bad_rate_pct
FROM v_base GROUP BY verification_status ORDER BY loans DESC;

-- ##Q6.3 WHY verified borrowers look worse: mix of loan size, grade, rate, term (and like-for-like bad rate by grade group)
SELECT verification_status,
       ROUND(AVG(loan_amount)) AS avg_loan, ROUND(100*AVG(int_rate),2) AS avg_rate_pct,
       ROUND(100*AVG(term_m=60),1) AS pct_60m, ROUND(100*AVG(grade IN ('D','E','F','G')),1) AS pct_grade_D_to_G,
       ROUND(100*SUM(is_bad AND grade IN ('A','B'))/SUM(is_resolved AND grade IN ('A','B')),2) AS bad_rate_AB_pct,
       ROUND(100*SUM(is_bad AND grade IN ('C','D'))/SUM(is_resolved AND grade IN ('C','D')),2) AS bad_rate_CD_pct,
       ROUND(100*SUM(is_bad AND grade IN ('E','F','G'))/SUM(is_resolved AND grade IN ('E','F','G')),2) AS bad_rate_EFG_pct
FROM v_base GROUP BY verification_status;

-- ##Q7.1 Average interest rate by grade
SELECT grade, COUNT(*) AS loans, ROUND(100*AVG(int_rate),2) AS avg_int_rate_pct FROM v_base GROUP BY grade ORDER BY grade;

-- ##Q7.2 Average interest rate by purpose
SELECT purpose, COUNT(*) AS loans, ROUND(100*AVG(int_rate),2) AS avg_int_rate_pct FROM v_base GROUP BY purpose ORDER BY avg_int_rate_pct DESC;

-- ##Q7.3 Average interest rate by region
SELECT region, COUNT(*) AS loans, ROUND(100*AVG(int_rate),2) AS avg_int_rate_pct FROM v_base GROUP BY region ORDER BY avg_int_rate_pct DESC;

-- ##Q7.4 Interest rate vs bad-loan rate by grade: is pricing in line with risk?
SELECT grade, ROUND(100*AVG(int_rate),2) AS avg_int_rate_pct,
       ROUND(100*SUM(is_bad)/SUM(is_resolved),2) AS bad_rate_pct,
       ROUND(100*AVG(int_rate) - 100*SUM(is_bad)/SUM(is_resolved),2) AS rate_minus_bad_rate_pts,
       ROUND((100*AVG(int_rate)-LAG(100*AVG(int_rate)) OVER (ORDER BY grade)),2) AS rate_step_up_pts,
       ROUND((100*SUM(is_bad)/SUM(is_resolved) - LAG(100*SUM(is_bad)/SUM(is_resolved)) OVER (ORDER BY grade)),2) AS bad_rate_step_up_pts
FROM v_base GROUP BY grade ORDER BY grade;

-- ##Q8 Loan purpose trends: rank by volume and funded amount, bad-loan rate, share of principal lost
WITH t AS (SELECT SUM(CASE WHEN is_bad THEN funded_amount END) AS total_lost FROM v_base)
SELECT p.purpose, COUNT(*) AS loans,
       RANK() OVER (ORDER BY COUNT(*) DESC)                         AS rank_by_loans,
       ROUND(SUM(funded_amount))                                    AS funded_amount,
       RANK() OVER (ORDER BY SUM(funded_amount) DESC)               AS rank_by_funded,
       ROUND(100*SUM(is_bad)/SUM(is_resolved),2)                    AS bad_rate_pct,
       ROUND(SUM(CASE WHEN is_bad THEN funded_amount END))          AS principal_lost,
       ROUND(100*SUM(CASE WHEN is_bad THEN funded_amount END)/ (SELECT total_lost FROM t),2) AS share_of_principal_lost_pct
FROM v_base p JOIN loan_purposes lp ON lp.purpose = p.purpose
GROUP BY p.purpose ORDER BY funded_amount DESC;

-- ##Q9.1 Income vs default: five income bands
SELECT income_band, COUNT(*) AS loans, ROUND(AVG(loan_amount)) AS avg_loan,
       ROUND(100*AVG(int_rate),2) AS avg_int_rate_pct, ROUND(100*AVG(pti),2) AS avg_pti_pct,
       ROUND(100*SUM(is_bad)/SUM(is_resolved),2) AS bad_rate_pct
FROM v_base GROUP BY income_band ORDER BY income_band;

-- ##Q9.2 Cross-check with NTILE(5): income quintiles (equal-size groups) vs bad-loan rate
WITH q AS (SELECT *, NTILE(5) OVER (ORDER BY annual_inc) AS inc_quintile FROM v_base)
SELECT inc_quintile, ROUND(MIN(annual_inc)) AS min_inc, ROUND(MAX(annual_inc)) AS max_inc, COUNT(*) AS loans,
       ROUND(100*SUM(is_bad)/SUM(is_resolved),2) AS bad_rate_pct
FROM q GROUP BY inc_quintile ORDER BY inc_quintile;

-- ##Q10.1 Delinquent loan monitoring: top 10 per state, ranked by severity then funded amount (DENSE_RANK)
WITH d AS (
  SELECT customer_id, state, grade, loan_amount, installment, ROUND(100*pti,2) AS pti_pct, loan_status, funded_amount,
         CASE loan_status WHEN 'Late (31-120 days)' THEN 1 WHEN 'Late (16-30 days)' THEN 2 ELSE 3 END AS severity
  FROM v_base WHERE is_delinq),
k AS (SELECT d.*, DENSE_RANK() OVER (PARTITION BY state ORDER BY severity, funded_amount DESC) AS state_rank FROM d)
SELECT state, state_rank, customer_id, grade, loan_amount, installment, pti_pct, loan_status
FROM k WHERE state_rank <= 10
ORDER BY state, state_rank, customer_id;

-- ##Q10.2 Total amount at risk by delinquency status
SELECT loan_status, COUNT(*) AS loans, ROUND(SUM(funded_amount)) AS amount_at_risk,
       ROUND(100*SUM(funded_amount)/SUM(SUM(funded_amount)) OVER (),1) AS pct_of_amount
FROM v_base WHERE is_delinq GROUP BY loan_status ORDER BY FIELD(loan_status,'Late (31-120 days)','Late (16-30 days)','In Grace Period');

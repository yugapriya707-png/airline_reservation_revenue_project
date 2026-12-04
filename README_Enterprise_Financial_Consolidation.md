# Enterprise Financial Consolidation & Regulatory Reporting

## Project Overview

A MySQL database project for managing multi-entity financial
information, general-ledger journals, accounts payable and receivable,
foreign-exchange rates, intercompany records, consolidation entries, and
audit evidence.

## Technology Stack

-   MySQL 8.0+
-   MySQL Workbench
-   Database: `enterprise_finance`
-   Character set: `utf8mb4`

## Main Modules

1.  Legal Entity Management
2.  Chart of Accounts
3.  Account Mapping
4.  Financial Period Management
5.  General Ledger and Journal Processing
6.  Accounts Payable (AP)
7.  Accounts Receivable (AR)
8.  Foreign Exchange Rates
9.  Intercompany Accounting
10. Consolidation and Elimination Entries
11. Audit Tracking

## Key Database Objects

-   Tables: `legal_entities`, `chart_of_accounts`, `account_mappings`,
    `periods`, `journal_batches`, `journal_lines`, `ap_invoices`,
    `ar_invoices`, `fx_rates`, `intercompany_entries`,
    `consolidation_runs`, `consolidation_eliminations`,
    `audit_evidence`.
-   Stored procedures: `sp_create_journal`, `sp_post_journal`,
    `sp_close_period`.
-   Reporting views: `vw_trial_balance`, `vw_posted_journal_summary`.
-   Triggers and constraints enforce journal validation and accounting
    controls.

## Core Business Rules

-   Journals must belong to a valid open financial period.
-   A journal must contain at least two lines before posting.
-   Total debit must equal total credit before a journal can be posted.
-   Closed periods cannot accept new journal activity.
-   Important posting and period-closing actions are recorded for audit
    review.

## Setup and Execution

1.  Start MySQL Server and open MySQL Workbench.
2.  Connect to your MySQL instance.
3.  Open
    `enterprise_financial_consolidation_mysql_workbench_fixed_v2.sql`.
4.  Review the script and execute it using the lightning-bolt button.
5.  Check Action Output for errors.
6.  Refresh Schemas and confirm that `enterprise_finance` exists.

> **Warning:** The setup script drops and recreates project objects and
> may delete existing project data. Back up any data you need before
> running it.

## Verification Queries

``` sql
USE enterprise_finance;

SELECT * FROM legal_entities ORDER BY entity_code;
SELECT * FROM chart_of_accounts ORDER BY account_code;
SELECT * FROM periods;
SELECT * FROM vw_posted_journal_summary;
SELECT * FROM vw_trial_balance;
SELECT * FROM audit_evidence ORDER BY audit_id DESC;
```

## Scope

This is an educational/demo database project. Its records and exchange
rates are illustrative, not real financial statements or approved
regulatory data. Production deployment would require additional
security, approvals, reconciliation, backup, and jurisdiction-specific
compliance controls.

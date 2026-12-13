# FruitSeller Database

All schema changes are managed through Liquibase.

## Layout

- `changelog/db.changelog-master.xml`: master changelog.
- `changelog/changes/`: ordered Liquibase changeSets.
- `changelog/sql/`: SQL Server-specific scripts.
- `liquibase.properties.example`: local configuration template.

## Run locally

1. Install Liquibase and make the Microsoft SQL Server JDBC driver available.
2. Copy `liquibase.properties.example` to `liquibase.properties`.
3. Set the SQL Server URL, username and password. Do not commit real credentials.
4. Create the target database first; Liquibase manages schema changes, not database provisioning.
5. Run `liquibase validate`.
6. Run `liquibase update-sql` and inspect the generated SQL.
7. Back up the database, then run `liquibase update`.

## ChangeSet 001

Creates `dbo.SalePayments` and migrates legacy `dbo.Payments` to eligible sales using assumed oldest-sale-first allocation. Shop opening balances are settled first. Payments are processed by payment date and ID; sales are processed by sale date and ID. Payments are not allocated to sales dated after the payment.

Original `dbo.Payments` rows are retained. `LegacyPaymentId` identifies the source payment for inferred allocations. FIFO is an assumption, not proof of the original invoice attribution. Review both verification result sets before production deployment.

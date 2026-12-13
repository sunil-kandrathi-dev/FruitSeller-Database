# FruitSeller Database Repository

All database source files and schema changes for the FruitSeller application live under `FruitSellerDB/`.

## Repository architecture

```
FruitSeller-Database/
└── FruitSellerDB/
    ├── DB Objects/
    │   └── Schemas/
    │       └── dbo/
    │           ├── Tables/
    │           ├── Views/
    │           ├── Stored Procedures/
    │           ├── Functions/
    │           ├── Triggers/
    │           └── Indexes/
    ├── Seed Data/
    ├── Liquibase/
    │   ├── changelog/
    │   │   ├── db.changelog-master.xml
    │   │   ├── changes/
    │   │   └── sql/
    │   └── liquibase.properties.example
    └── README.md
```

## Folder responsibilities

- **DB Objects/Schemas/dbo**: organised source/reference definitions for database objects, grouped by SQL schema and object type.
- **Seed Data**: controlled lookup/reference data scripts. Do not store production customer or transaction data here.
- **Liquibase/changelog**: ordered, version-controlled database deployments. The master changelog includes each changeSet in deployment order.
- **Liquibase/changelog/changes**: Liquibase XML changeSets.
- **Liquibase/changelog/sql**: SQL Server-specific scripts invoked by Liquibase changeSets.

Liquibase changeSets are the deployment source of truth. Do not independently deploy object scripts from DB Objects; keep those definitions aligned with the versioned Liquibase changes.

## Configure Liquibase

1. Install Liquibase and make the Microsoft SQL Server JDBC driver available.
2. Copy `FruitSellerDB/Liquibase/liquibase.properties.example` to a local properties file and provide credentials securely.
3. Ensure the target database exists.
4. From the repository root, run `liquibase --defaults-file=FruitSellerDB/Liquibase/liquibase.properties validate`.
5. Review `liquibase update-sql` output before applying.
6. Back up the database, then run `liquibase update`.

Never commit real database credentials. Liquibase manages schema changes; it does not provision the SQL Server database itself.

## Change 001: Sale payments and historical FIFO allocation

Creates `dbo.SalePayments` and migrates legacy `dbo.Payments` to eligible sales using assumed oldest-sale-first allocation. Shop opening balances are settled first. Payments are processed by payment date and ID; eligible sales are processed by sale date and ID. Payments are not allocated to sales dated after the payment.

Original `dbo.Payments` rows are retained. `LegacyPaymentId` identifies the source payment for inferred allocations. FIFO is an assumption, not proof of the original invoice attribution. Review verification result sets and back up the database before deployment.

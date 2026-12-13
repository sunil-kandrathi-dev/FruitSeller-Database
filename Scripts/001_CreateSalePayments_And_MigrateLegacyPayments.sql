/*
    FruitSeller - Sale-level customer payment tracking
    --------------------------------------------------
    Creates dbo.SalePayments and migrates existing dbo.Payments rows
    to individual sales using oldest-sale-first (FIFO) allocation.

    FIFO allocation order:
      Sales:    SaleDate, SaleId
      Payments: PaymentDate, PaymentId

    Important accounting treatment:
      Shops.OpeningBalance is treated as debt that existed before the
      recorded sales. Historical customer payments settle OpeningBalance
      first, then settle sales FIFO. Any excess payments beyond all recorded
      debt remain unallocated and are not turned into negative sale balances.

    Legacy Payments rows are retained unchanged. Each generated SalePayments
    allocation stores LegacyPaymentId so the inferred allocation is auditable.
    The migration is guarded by dbo.FruitSellerMigrationHistory and runs once.
*/

SET NOCOUNT ON;
SET XACT_ABORT ON;

BEGIN TRY
    BEGIN TRANSACTION;

    IF OBJECT_ID(N'dbo.SalePayments', N'U') IS NULL
    BEGIN
        CREATE TABLE dbo.SalePayments
        (
            SalePaymentId BIGINT IDENTITY(1,1) NOT NULL,
            SaleId INT NOT NULL,
            Amount DECIMAL(19,2) NOT NULL,
            PaymentDate DATE NOT NULL,
            PaymentMethod NVARCHAR(10) NOT NULL,
            ReferenceNumber NVARCHAR(100) NULL,
            Notes NVARCHAR(500) NULL,
            LegacyPaymentId INT NULL,
            CreatedAt DATETIME2(3) NOT NULL
                CONSTRAINT DF_SalePayments_CreatedAt DEFAULT (SYSUTCDATETIME()),

            CONSTRAINT PK_SalePayments PRIMARY KEY CLUSTERED (SalePaymentId),
            CONSTRAINT FK_SalePayments_Sales
                FOREIGN KEY (SaleId) REFERENCES dbo.Sales(SaleId),
            CONSTRAINT FK_SalePayments_LegacyPayments
                FOREIGN KEY (LegacyPaymentId) REFERENCES dbo.Payments(PaymentId),
            CONSTRAINT CK_SalePayments_Amount CHECK (Amount > 0),
            CONSTRAINT CK_SalePayments_Method
                CHECK (PaymentMethod IN (N'Cash', N'UPI'))
        );
    END;

    IF NOT EXISTS
    (
        SELECT 1
        FROM sys.indexes
        WHERE object_id = OBJECT_ID(N'dbo.SalePayments')
          AND name = N'IX_SalePayments_SaleId_PaymentDate'
    )
    BEGIN
        CREATE INDEX IX_SalePayments_SaleId_PaymentDate
            ON dbo.SalePayments (SaleId, PaymentDate, SalePaymentId);
    END;

    IF OBJECT_ID(N'dbo.FruitSellerMigrationHistory', N'U') IS NULL
    BEGIN
        CREATE TABLE dbo.FruitSellerMigrationHistory
        (
            MigrationName NVARCHAR(200) NOT NULL,
            AppliedAt DATETIME2(3) NOT NULL
                CONSTRAINT DF_FruitSellerMigrationHistory_AppliedAt DEFAULT (SYSUTCDATETIME()),
            CONSTRAINT PK_FruitSellerMigrationHistory PRIMARY KEY (MigrationName)
        );
    END;

    IF NOT EXISTS
    (
        SELECT 1
        FROM dbo.FruitSellerMigrationHistory
        WHERE MigrationName = N'001_CreateSalePayments_And_MigrateLegacyPayments'
    )
    BEGIN
        ;WITH SalesRunning AS
        (
            SELECT
                s.SaleId,
                s.ShopId,
                s.SaleDate,
                CAST(COALESCE(s.TotalAmount, s.BoxQuantity * s.PricePerBox) AS DECIMAL(19,2)) AS SaleAmount,
                SUM(CAST(COALESCE(s.TotalAmount, s.BoxQuantity * s.PricePerBox) AS DECIMAL(19,2)))
                    OVER
                    (
                        PARTITION BY s.ShopId
                        ORDER BY s.SaleDate, s.SaleId
                        ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
                    ) AS SaleEnd
            FROM dbo.Sales s
        ),
        SalesIntervals AS
        (
            SELECT
                SaleId,
                ShopId,
                SaleDate,
                SaleAmount,
                SaleEnd - SaleAmount AS SaleStart,
                SaleEnd
            FROM SalesRunning
        ),
        PaymentsRunning AS
        (
            SELECT
                p.PaymentId,
                p.ShopId,
                p.PaymentDate,
                p.PaymentMethod,
                p.Amount,
                p.CreatedAt,
                COALESCE(sh.OpeningBalance, 0)
                    + SUM(p.Amount) OVER
                    (
                        PARTITION BY p.ShopId
                        ORDER BY p.PaymentDate, p.PaymentId
                        ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
                    ) AS PaymentEnd,
                COALESCE(sh.OpeningBalance, 0)
                    + SUM(p.Amount) OVER
                    (
                        PARTITION BY p.ShopId
                        ORDER BY p.PaymentDate, p.PaymentId
                        ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING
                    ) AS PaymentStart
            FROM dbo.Payments p
            INNER JOIN dbo.Shops sh ON sh.ShopId = p.ShopId
        ),
        Allocations AS
        (
            SELECT
                si.SaleId,
                pr.PaymentId,
                pr.PaymentDate,
                pr.PaymentMethod,
                pr.CreatedAt,
                CAST(
                    CASE WHEN si.SaleEnd < pr.PaymentEnd THEN si.SaleEnd ELSE pr.PaymentEnd END
                    -
                    CASE WHEN si.SaleStart > pr.PaymentStart THEN si.SaleStart ELSE pr.PaymentStart END
                    AS DECIMAL(19,2)
                ) AS AllocatedAmount
            FROM SalesIntervals si
            INNER JOIN PaymentsRunning pr
                ON pr.ShopId = si.ShopId
               AND si.SaleEnd > pr.PaymentStart
               AND pr.PaymentEnd > si.SaleStart
        )
        INSERT INTO dbo.SalePayments
        (
            SaleId,
            Amount,
            PaymentDate,
            PaymentMethod,
            ReferenceNumber,
            Notes,
            LegacyPaymentId,
            CreatedAt
        )
        SELECT
            a.SaleId,
            a.AllocatedAmount,
            a.PaymentDate,
            a.PaymentMethod,
            NULL,
            CONCAT(
                N'Inferred FIFO allocation from legacy Payments.PaymentId=',
                a.PaymentId,
                N'. This is not the original sale-level payment attribution.'
            ),
            a.PaymentId,
            COALESCE(a.CreatedAt, SYSUTCDATETIME())
        FROM Allocations a
        WHERE a.AllocatedAmount > 0;

        INSERT INTO dbo.FruitSellerMigrationHistory (MigrationName)
        VALUES (N'001_CreateSalePayments_And_MigrateLegacyPayments');
    END;

    COMMIT TRANSACTION;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0
        ROLLBACK TRANSACTION;

    THROW;
END CATCH;

/*
    Post-migration verification:
    1. Compare legacy payments with their FIFO allocations.
    2. Review sale-level paid and outstanding amounts.
*/

SELECT
    s.SaleId,
    sh.ShopName,
    s.SaleDate,
    f.FruitName,
    s.BoxQuantity,
    s.TotalAmount,
    COALESCE(SUM(sp.Amount), 0) AS PaidAmount,
    s.TotalAmount - COALESCE(SUM(sp.Amount), 0) AS OutstandingAmount,
    CASE
        WHEN COALESCE(SUM(sp.Amount), 0) >= s.TotalAmount THEN N'Paid'
        WHEN COALESCE(SUM(sp.Amount), 0) = 0 THEN N'Unpaid'
        ELSE N'Partially paid'
    END AS PaymentStatus
FROM dbo.Sales s
INNER JOIN dbo.Shops sh ON sh.ShopId = s.ShopId
INNER JOIN dbo.Fruits f ON f.FruitId = s.FruitId
LEFT JOIN dbo.SalePayments sp ON sp.SaleId = s.SaleId
GROUP BY
    s.SaleId, sh.ShopName, s.SaleDate, f.FruitName,
    s.BoxQuantity, s.TotalAmount
ORDER BY s.SaleDate, s.SaleId;

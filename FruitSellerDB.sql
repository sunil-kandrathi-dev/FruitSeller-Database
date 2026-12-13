/*
===============================================================================
FruitSeller Database - Sale Payment Tracking
===============================================================================

Purpose
-------
1. Create dbo.SalePayments so customer payments can be linked to individual
   sales, just like dbo.SupplierPayments links payments to purchases.
2. Migrate existing dbo.Payments to sales using an assumed FIFO allocation.
3. Preserve dbo.Payments and every original payment row.
4. Provide verification queries for sale balances and unallocated payments.

FIFO assumptions
----------------
- Shops.OpeningBalance represents debt that existed before recorded sales.
- Payments are processed by PaymentDate, then PaymentId.
- Each payment settles the remaining opening balance first.
- Any remaining amount is applied to the oldest eligible unpaid sale:
  SaleDate, then SaleId.
- A payment is never allocated to a sale dated after that payment.
- Amounts that cannot be allocated remain unallocated; they are not discarded.

IMPORTANT
---------
FIFO is an inferred historical allocation. It does NOT prove which sale the
customer originally intended to pay.
Back up the database before running this script.
Run this script against the FruitSeller database.
This script is designed to run once. The migration history check prevents
the historical allocation from being repeated on later executions.
===============================================================================
*/

SET NOCOUNT ON;
SET XACT_ABORT ON;

BEGIN TRY
    BEGIN TRANSACTION;

    ---------------------------------------------------------------------------
    -- STEP 1: Create a migration history table.
    -- It records that the one-time historical FIFO migration has completed.
    ---------------------------------------------------------------------------
    IF OBJECT_ID(N'dbo.FruitSellerMigrationHistory', N'U') IS NULL
    BEGIN
        CREATE TABLE dbo.FruitSellerMigrationHistory
        (
            MigrationName NVARCHAR(200) NOT NULL,
            AppliedAt DATETIME2(3) NOT NULL
                CONSTRAINT DF_FruitSellerMigrationHistory_AppliedAt
                DEFAULT (SYSUTCDATETIME()),

            CONSTRAINT PK_FruitSellerMigrationHistory
                PRIMARY KEY (MigrationName)
        );
    END;

    ---------------------------------------------------------------------------
    -- STEP 2: Create SalePayments.
    -- One sale can have many payments (full or partial payments).
    -- LegacyPaymentId links an inferred allocation to its original Payments row.
    ---------------------------------------------------------------------------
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
                CONSTRAINT DF_SalePayments_CreatedAt
                DEFAULT (SYSUTCDATETIME()),

            CONSTRAINT PK_SalePayments
                PRIMARY KEY CLUSTERED (SalePaymentId),

            CONSTRAINT FK_SalePayments_Sales
                FOREIGN KEY (SaleId)
                REFERENCES dbo.Sales(SaleId),

            CONSTRAINT FK_SalePayments_LegacyPayments
                FOREIGN KEY (LegacyPaymentId)
                REFERENCES dbo.Payments(PaymentId),

            CONSTRAINT CK_SalePayments_Amount
                CHECK (Amount > 0),

            CONSTRAINT CK_SalePayments_Method
                CHECK (PaymentMethod IN (N'Cash', N'UPI'))
        );
    END;

    ---------------------------------------------------------------------------
    -- STEP 3: Add an index for loading payment history by sale.
    ---------------------------------------------------------------------------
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

    ---------------------------------------------------------------------------
    -- STEP 4: Migrate existing shop-level payments to individual sales.
    -- This block runs only once, based on the migration history record.
    ---------------------------------------------------------------------------
    IF NOT EXISTS
    (
        SELECT 1
        FROM dbo.FruitSellerMigrationHistory
        WHERE MigrationName = N'001_SalePayments_FIFO_LegacyMigration'
    )
    BEGIN
        DECLARE
            @PaymentId INT,
            @ShopId INT,
            @PaymentAmount DECIMAL(19,2),
            @PaymentDate DATE,
            @PaymentMethod NVARCHAR(10),
            @PaymentCreatedAt DATETIME2(3),
            @OpeningBalanceRemaining DECIMAL(19,2),
            @AmountRemaining DECIMAL(19,2),
            @SaleId INT,
            @SaleAmount DECIMAL(19,2),
            @SalePaid DECIMAL(19,2),
            @SaleBalance DECIMAL(19,2),
            @AllocationAmount DECIMAL(19,2);

        -- Keep the remaining opening balance separately for each shop.
        DECLARE @ShopOpeningBalances TABLE
        (
            ShopId INT NOT NULL PRIMARY KEY,
            RemainingOpeningBalance DECIMAL(19,2) NOT NULL
        );

        INSERT INTO @ShopOpeningBalances (ShopId, RemainingOpeningBalance)
        SELECT ShopId, OpeningBalance
        FROM dbo.Shops;

        -- Process every old payment in chronological order for each shop.
        DECLARE LegacyPaymentsCursor CURSOR LOCAL FAST_FORWARD FOR
            SELECT
                PaymentId,
                ShopId,
                Amount,
                PaymentDate,
                PaymentMethod,
                CreatedAt
            FROM dbo.Payments
            ORDER BY ShopId, PaymentDate, PaymentId;

        OPEN LegacyPaymentsCursor;

        FETCH NEXT FROM LegacyPaymentsCursor
        INTO
            @PaymentId,
            @ShopId,
            @PaymentAmount,
            @PaymentDate,
            @PaymentMethod,
            @PaymentCreatedAt;

        WHILE @@FETCH_STATUS = 0
        BEGIN
            SELECT
                @OpeningBalanceRemaining = RemainingOpeningBalance
            FROM @ShopOpeningBalances
            WHERE ShopId = @ShopId;

            SET @OpeningBalanceRemaining =
                COALESCE(@OpeningBalanceRemaining, 0);

            SET @AmountRemaining = @PaymentAmount;

            ---------------------------------------------------------------
            -- STEP 4A: Settle opening balance before settling sales.
            ---------------------------------------------------------------
            IF @OpeningBalanceRemaining > 0
               AND @AmountRemaining > 0
            BEGIN
                SET @AllocationAmount =
                    CASE
                        WHEN @AmountRemaining < @OpeningBalanceRemaining
                            THEN @AmountRemaining
                        ELSE @OpeningBalanceRemaining
                    END;

                SET @OpeningBalanceRemaining =
                    @OpeningBalanceRemaining - @AllocationAmount;

                SET @AmountRemaining =
                    @AmountRemaining - @AllocationAmount;

                UPDATE @ShopOpeningBalances
                SET RemainingOpeningBalance = @OpeningBalanceRemaining
                WHERE ShopId = @ShopId;
            END;

            ---------------------------------------------------------------
            -- STEP 4B: Allocate remaining payment to oldest unpaid sale.
            -- Only sales dated on/before this payment date are eligible.
            ---------------------------------------------------------------
            WHILE @AmountRemaining > 0
            BEGIN
                SET @SaleId = NULL;
                SET @SaleAmount = NULL;
                SET @SalePaid = NULL;
                SET @SaleBalance = NULL;

                SELECT TOP (1)
                    @SaleId = s.SaleId,
                    @SaleAmount =
                        CAST(
                            COALESCE(
                                s.TotalAmount,
                                s.BoxQuantity * s.PricePerBox
                            ) AS DECIMAL(19,2)
                        ),
                    @SalePaid =
                        CAST(COALESCE(paymentTotals.TotalPaid, 0)
                            AS DECIMAL(19,2))
                FROM dbo.Sales AS s
                OUTER APPLY
                (
                    SELECT SUM(sp.Amount) AS TotalPaid
                    FROM dbo.SalePayments AS sp
                    WHERE sp.SaleId = s.SaleId
                ) AS paymentTotals
                WHERE s.ShopId = @ShopId
                  AND s.SaleDate <= @PaymentDate
                  AND CAST(
                        COALESCE(
                            s.TotalAmount,
                            s.BoxQuantity * s.PricePerBox
                        ) AS DECIMAL(19,2)
                      ) > CAST(COALESCE(paymentTotals.TotalPaid, 0)
                            AS DECIMAL(19,2))
                ORDER BY s.SaleDate, s.SaleId;

                -- No eligible unpaid sale remains for this payment.
                IF @SaleId IS NULL
                    BREAK;

                SET @SaleBalance = @SaleAmount - @SalePaid;

                SET @AllocationAmount =
                    CASE
                        WHEN @AmountRemaining < @SaleBalance
                            THEN @AmountRemaining
                        ELSE @SaleBalance
                    END;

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
                VALUES
                (
                    @SaleId,
                    @AllocationAmount,
                    @PaymentDate,
                    @PaymentMethod,
                    NULL,
                    CONCAT(
                        N'Assumed FIFO allocation from legacy Payments.PaymentId=',
                        @PaymentId,
                        N'. Original sale-level attribution was not recorded.'
                    ),
                    @PaymentId,
                    COALESCE(@PaymentCreatedAt, SYSUTCDATETIME())
                );

                SET @AmountRemaining =
                    @AmountRemaining - @AllocationAmount;
            END;

            FETCH NEXT FROM LegacyPaymentsCursor
            INTO
                @PaymentId,
                @ShopId,
                @PaymentAmount,
                @PaymentDate,
                @PaymentMethod,
                @PaymentCreatedAt;
        END;

        CLOSE LegacyPaymentsCursor;
        DEALLOCATE LegacyPaymentsCursor;

        -- Record completion only after all historical payments are processed.
        INSERT INTO dbo.FruitSellerMigrationHistory (MigrationName)
        VALUES (N'001_SalePayments_FIFO_LegacyMigration');
    END;

    COMMIT TRANSACTION;
END TRY
BEGIN CATCH
    IF CURSOR_STATUS('local', 'LegacyPaymentsCursor') >= 0
        CLOSE LegacyPaymentsCursor;

    IF CURSOR_STATUS('local', 'LegacyPaymentsCursor') >= -1
        DEALLOCATE LegacyPaymentsCursor;

    IF @@TRANCOUNT > 0
        ROLLBACK TRANSACTION;

    THROW;
END CATCH;

-------------------------------------------------------------------------------
-- STEP 5: VERIFICATION QUERY 1
-- Shows total, paid, outstanding and payment status for every sale.
-------------------------------------------------------------------------------
SELECT
    s.SaleId,
    sh.ShopName,
    s.SaleDate,
    f.FruitName,
    s.BoxQuantity,
    CAST(
        COALESCE(s.TotalAmount, s.BoxQuantity * s.PricePerBox)
        AS DECIMAL(19,2)
    ) AS TotalAmount,
    CAST(COALESCE(SUM(sp.Amount), 0) AS DECIMAL(19,2)) AS PaidAmount,
    CAST(
        COALESCE(s.TotalAmount, s.BoxQuantity * s.PricePerBox)
        - COALESCE(SUM(sp.Amount), 0)
        AS DECIMAL(19,2)
    ) AS OutstandingAmount,
    CASE
        WHEN COALESCE(SUM(sp.Amount), 0)
             >= COALESCE(s.TotalAmount, s.BoxQuantity * s.PricePerBox)
            THEN N'Paid'
        WHEN COALESCE(SUM(sp.Amount), 0) = 0
            THEN N'Unpaid'
        ELSE N'Partially paid'
    END AS PaymentStatus
FROM dbo.Sales AS s
INNER JOIN dbo.Shops AS sh
    ON sh.ShopId = s.ShopId
INNER JOIN dbo.Fruits AS f
    ON f.FruitId = s.FruitId
LEFT JOIN dbo.SalePayments AS sp
    ON sp.SaleId = s.SaleId
GROUP BY
    s.SaleId,
    sh.ShopName,
    s.SaleDate,
    f.FruitName,
    s.BoxQuantity,
    s.TotalAmount,
    s.PricePerBox
ORDER BY
    s.SaleDate,
    s.SaleId;

-------------------------------------------------------------------------------
-- STEP 6: VERIFICATION QUERY 2
-- Shows old payments that were not allocated to sales.
-- This includes opening-balance settlements and any excess/unmatched amount.
-------------------------------------------------------------------------------
SELECT
    p.PaymentId,
    sh.ShopName,
    p.PaymentDate,
    p.Amount AS LegacyPaymentAmount,
    COALESCE(SUM(sp.Amount), 0) AS AllocatedToSales,
    p.Amount - COALESCE(SUM(sp.Amount), 0) AS NotAllocatedToSales
FROM dbo.Payments AS p
INNER JOIN dbo.Shops AS sh
    ON sh.ShopId = p.ShopId
LEFT JOIN dbo.SalePayments AS sp
    ON sp.LegacyPaymentId = p.PaymentId
GROUP BY
    p.PaymentId,
    sh.ShopName,
    p.PaymentDate,
    p.Amount
HAVING p.Amount > COALESCE(SUM(sp.Amount), 0)
ORDER BY
    p.PaymentDate,
    p.PaymentId;

-------------------------------------------------------------------------------
-- END OF FRUITSELLER SALE PAYMENT DATABASE SCRIPT
-------------------------------------------------------------------------------

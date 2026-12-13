/*
 FruitSeller: sale-level customer payments + historical FIFO migration.

 Run against the FruitSeller database. This script:
 1. Creates dbo.SalePayments.
 2. Creates a migration history table.
 3. Allocates legacy dbo.Payments to eligible sales oldest-first (SaleDate, SaleId).
 4. Applies payments to Shops.OpeningBalance before sale balances.
 5. Never allocates a payment to a sale dated after that payment.
 6. Preserves dbo.Payments unchanged and stores LegacyPaymentId on inferred rows.

 FIFO is an assumed historical allocation, not proof of which invoice was paid.
 Any amount left after opening balance and eligible prior sales remains unallocated.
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
        SELECT 1 FROM sys.indexes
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
        SELECT 1 FROM dbo.FruitSellerMigrationHistory
        WHERE MigrationName = N'001_CreateSalePayments_And_MigrateLegacyPayments'
    )
    BEGIN
        DECLARE
            @PaymentId INT,
            @ShopId INT,
            @PaymentAmount DECIMAL(19,2),
            @PaymentDate DATE,
            @PaymentMethod NVARCHAR(10),
            @PaymentCreatedAt DATETIME2(3),
            @OpeningBalance DECIMAL(19,2),
            @PriorPayments DECIMAL(19,2),
            @OpeningBalanceRemaining DECIMAL(19,2),
            @AmountToAllocate DECIMAL(19,2),
            @SaleId INT,
            @SaleAmount DECIMAL(19,2),
            @SalePaid DECIMAL(19,2),
            @SaleBalance DECIMAL(19,2),
            @AllocationAmount DECIMAL(19,2);

        DECLARE LegacyPaymentCursor CURSOR LOCAL FAST_FORWARD FOR
            SELECT PaymentId, ShopId, Amount, PaymentDate, PaymentMethod, CreatedAt
            FROM dbo.Payments
            ORDER BY ShopId, PaymentDate, PaymentId;

        OPEN LegacyPaymentCursor;

        FETCH NEXT FROM LegacyPaymentCursor
        INTO @PaymentId, @ShopId, @PaymentAmount, @PaymentDate, @PaymentMethod, @PaymentCreatedAt;

        WHILE @@FETCH_STATUS = 0
        BEGIN
            SELECT @OpeningBalance = OpeningBalance
            FROM dbo.Shops
            WHERE ShopId = @ShopId;

            SELECT @PriorPayments = COALESCE(SUM(Amount), 0)
            FROM dbo.Payments
            WHERE ShopId = @ShopId
              AND (PaymentDate < @PaymentDate
                   OR (PaymentDate = @PaymentDate AND PaymentId < @PaymentId));

            SET @OpeningBalanceRemaining =
                CASE
                    WHEN @OpeningBalance > @PriorPayments
                    THEN @OpeningBalance - @PriorPayments
                    ELSE 0
                END;

            SET @AmountToAllocate = @PaymentAmount;

            -- Historical payments first settle the shop's opening debt.
            IF @OpeningBalanceRemaining > 0 AND @AmountToAllocate > 0
            BEGIN
                SET @AllocationAmount =
                    CASE WHEN @AmountToAllocate < @OpeningBalanceRemaining
                         THEN @AmountToAllocate ELSE @OpeningBalanceRemaining END;
                SET @AmountToAllocate = @AmountToAllocate - @AllocationAmount;
            END;

            -- Then allocate remaining amount to the oldest unpaid sale
            -- that existed on or before this payment date.
            WHILE @AmountToAllocate > 0
            BEGIN
                SET @SaleId = NULL;
                SET @SaleBalance = 0;

                SELECT TOP (1)
                    @SaleId = s.SaleId,
                    @SaleAmount = COALESCE(s.TotalAmount, s.BoxQuantity * s.PricePerBox),
                    @SalePaid = COALESCE
                    (
                        (
                            SELECT SUM(sp.Amount)
                            FROM dbo.SalePayments sp
                            WHERE sp.SaleId = s.SaleId
                        ),
                        0
                    )
                FROM dbo.Sales s
                WHERE s.ShopId = @ShopId
                  AND s.SaleDate <= @PaymentDate
                ORDER BY s.SaleDate, s.SaleId;

                IF @SaleId IS NULL
                    BREAK;

                SET @SaleBalance = @SaleAmount - @SalePaid;

                IF @SaleBalance <= 0
                BEGIN
                    -- Exclude fully paid sales on the next selection.
                    -- The NOT EXISTS predicate below is used by the next query.
                    SELECT TOP (1)
                        @SaleId = s.SaleId,
                        @SaleAmount = COALESCE(s.TotalAmount, s.BoxQuantity * s.PricePerBox),
                        @SalePaid = COALESCE
                        (
                            (SELECT SUM(sp.Amount) FROM dbo.SalePayments sp WHERE sp.SaleId = s.SaleId),
                            0
                        )
                    FROM dbo.Sales s
                    WHERE s.ShopId = @ShopId
                      AND s.SaleDate <= @PaymentDate
                      AND COALESCE(s.TotalAmount, s.BoxQuantity * s.PricePerBox) >
                          COALESCE((SELECT SUM(sp.Amount) FROM dbo.SalePayments sp WHERE sp.SaleId = s.SaleId), 0)
                    ORDER BY s.SaleDate, s.SaleId;

                    IF @SaleId IS NULL OR @SaleAmount <= @SalePaid
                        BREAK;

                    SET @SaleBalance = @SaleAmount - @SalePaid;
                END;

                SET @AllocationAmount =
                    CASE WHEN @AmountToAllocate < @SaleBalance
                         THEN @AmountToAllocate ELSE @SaleBalance END;

                INSERT INTO dbo.SalePayments
                (
                    SaleId, Amount, PaymentDate, PaymentMethod,
                    ReferenceNumber, Notes, LegacyPaymentId, CreatedAt
                )
                VALUES
                (
                    @SaleId, @AllocationAmount, @PaymentDate, @PaymentMethod,
                    NULL,
                    CONCAT(N'Assumed FIFO allocation from legacy Payments.PaymentId=', @PaymentId,
                           N'. Historical sale attribution was not recorded.'),
                    @PaymentId, COALESCE(@PaymentCreatedAt, SYSUTCDATETIME())
                );

                SET @AmountToAllocate = @AmountToAllocate - @AllocationAmount;
            END;

            FETCH NEXT FROM LegacyPaymentCursor
            INTO @PaymentId, @ShopId, @PaymentAmount, @PaymentDate, @PaymentMethod, @PaymentCreatedAt;
        END;

        CLOSE LegacyPaymentCursor;
        DEALLOCATE LegacyPaymentCursor;

        INSERT INTO dbo.FruitSellerMigrationHistory (MigrationName)
        VALUES (N'001_CreateSalePayments_And_MigrateLegacyPayments');
    END;

    COMMIT TRANSACTION;
END TRY
BEGIN CATCH
    IF CURSOR_STATUS('local', 'LegacyPaymentCursor') >= -1
    BEGIN
        CLOSE LegacyPaymentCursor;
        DEALLOCATE LegacyPaymentCursor;
    END;

    IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
    THROW;
END CATCH;

-- Verify sale-level paid amounts and balances.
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
GROUP BY s.SaleId, sh.ShopName, s.SaleDate, f.FruitName,
         s.BoxQuantity, s.TotalAmount
ORDER BY s.SaleDate, s.SaleId;

-- Legacy payments not fully allocated (for review; do not discard).
SELECT
    p.PaymentId,
    sh.ShopName,
    p.PaymentDate,
    p.Amount AS LegacyPaymentAmount,
    COALESCE(SUM(sp.Amount), 0) AS AllocatedToSales,
    p.Amount - COALESCE(SUM(sp.Amount), 0) AS NotAllocatedToSales
FROM dbo.Payments p
INNER JOIN dbo.Shops sh ON sh.ShopId = p.ShopId
LEFT JOIN dbo.SalePayments sp ON sp.LegacyPaymentId = p.PaymentId
GROUP BY p.PaymentId, sh.ShopName, p.PaymentDate, p.Amount
HAVING p.Amount > COALESCE(SUM(sp.Amount), 0)
ORDER BY p.PaymentDate, p.PaymentId;

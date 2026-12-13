/*
 FruitSeller database change 001: sale payments and historical FIFO allocation.
 SQL Server only. Existing dbo.Payments rows are retained unchanged.
 OpeningBalance is treated as older debt and settled first. Payments are then
 allocated to eligible unpaid sales in SaleDate, SaleId order. A payment is
 never allocated to a sale dated after that payment. Excess remains unallocated.
 FIFO is inferred historical attribution, not proof of the original invoice.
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
            CONSTRAINT FK_SalePayments_Sales FOREIGN KEY (SaleId) REFERENCES dbo.Sales(SaleId),
            CONSTRAINT FK_SalePayments_LegacyPayments FOREIGN KEY (LegacyPaymentId) REFERENCES dbo.Payments(PaymentId),
            CONSTRAINT CK_SalePayments_Amount CHECK (Amount > 0),
            CONSTRAINT CK_SalePayments_Method CHECK (PaymentMethod IN (N'Cash', N'UPI'))
        );
    END;

    IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.SalePayments') AND name = N'IX_SalePayments_SaleId_PaymentDate')
        CREATE INDEX IX_SalePayments_SaleId_PaymentDate ON dbo.SalePayments (SaleId, PaymentDate, SalePaymentId);

    IF OBJECT_ID(N'dbo.FruitSellerMigrationHistory', N'U') IS NULL
    BEGIN
        CREATE TABLE dbo.FruitSellerMigrationHistory
        (
            MigrationName NVARCHAR(200) NOT NULL,
            AppliedAt DATETIME2(3) NOT NULL CONSTRAINT DF_FruitSellerMigrationHistory_AppliedAt DEFAULT (SYSUTCDATETIME()),
            CONSTRAINT PK_FruitSellerMigrationHistory PRIMARY KEY (MigrationName)
        );
    END;

    IF NOT EXISTS (SELECT 1 FROM dbo.FruitSellerMigrationHistory WHERE MigrationName = N'001_CreateSalePayments_And_MigrateLegacyPayments')
    BEGIN
        DECLARE
            @PaymentId INT, @ShopId INT, @PaymentAmount DECIMAL(19,2),
            @PaymentDate DATE, @PaymentMethod NVARCHAR(10), @PaymentCreatedAt DATETIME2(3),
            @OpeningRemaining DECIMAL(19,2), @AmountRemaining DECIMAL(19,2),
            @SaleId INT, @SaleAmount DECIMAL(19,2), @SalePaid DECIMAL(19,2),
            @SaleBalance DECIMAL(19,2), @Allocation DECIMAL(19,2);

        DECLARE @Opening TABLE (ShopId INT PRIMARY KEY, Remaining DECIMAL(19,2) NOT NULL);
        INSERT INTO @Opening (ShopId, Remaining) SELECT ShopId, OpeningBalance FROM dbo.Shops;

        DECLARE PaymentCursor CURSOR LOCAL FAST_FORWARD FOR
            SELECT PaymentId, ShopId, Amount, PaymentDate, PaymentMethod, CreatedAt
            FROM dbo.Payments ORDER BY ShopId, PaymentDate, PaymentId;

        OPEN PaymentCursor;
        FETCH NEXT FROM PaymentCursor INTO @PaymentId, @ShopId, @PaymentAmount, @PaymentDate, @PaymentMethod, @PaymentCreatedAt;

        WHILE @@FETCH_STATUS = 0
        BEGIN
            SELECT @OpeningRemaining = Remaining FROM @Opening WHERE ShopId = @ShopId;
            SET @OpeningRemaining = COALESCE(@OpeningRemaining, 0);
            SET @AmountRemaining = @PaymentAmount;

            IF @OpeningRemaining > 0 AND @AmountRemaining > 0
            BEGIN
                SET @Allocation = CASE WHEN @AmountRemaining < @OpeningRemaining THEN @AmountRemaining ELSE @OpeningRemaining END;
                SET @OpeningRemaining -= @Allocation;
                SET @AmountRemaining -= @Allocation;
                UPDATE @Opening SET Remaining = @OpeningRemaining WHERE ShopId = @ShopId;
            END;

            WHILE @AmountRemaining > 0
            BEGIN
                SET @SaleId = NULL;
                SELECT TOP (1)
                    @SaleId = s.SaleId,
                    @SaleAmount = CAST(COALESCE(s.TotalAmount, s.BoxQuantity * s.PricePerBox) AS DECIMAL(19,2)),
                    @SalePaid = CAST(COALESCE(paid.TotalPaid, 0) AS DECIMAL(19,2))
                FROM dbo.Sales s
                OUTER APPLY (SELECT SUM(sp.Amount) AS TotalPaid FROM dbo.SalePayments sp WHERE sp.SaleId = s.SaleId) paid
                WHERE s.ShopId = @ShopId
                  AND s.SaleDate <= @PaymentDate
                  AND CAST(COALESCE(s.TotalAmount, s.BoxQuantity * s.PricePerBox) AS DECIMAL(19,2)) > CAST(COALESCE(paid.TotalPaid, 0) AS DECIMAL(19,2))
                ORDER BY s.SaleDate, s.SaleId;

                IF @SaleId IS NULL BREAK;

                SET @SaleBalance = @SaleAmount - @SalePaid;
                SET @Allocation = CASE WHEN @AmountRemaining < @SaleBalance THEN @AmountRemaining ELSE @SaleBalance END;

                INSERT INTO dbo.SalePayments (SaleId, Amount, PaymentDate, PaymentMethod, ReferenceNumber, Notes, LegacyPaymentId, CreatedAt)
                VALUES
                (
                    @SaleId, @Allocation, @PaymentDate, @PaymentMethod, NULL,
                    CONCAT(N'Assumed FIFO allocation from legacy Payments.PaymentId=', @PaymentId,
                           N'. Historical sale attribution was not recorded.'),
                    @PaymentId, COALESCE(@PaymentCreatedAt, SYSUTCDATETIME())
                );

                SET @AmountRemaining -= @Allocation;
            END;

            FETCH NEXT FROM PaymentCursor INTO @PaymentId, @ShopId, @PaymentAmount, @PaymentDate, @PaymentMethod, @PaymentCreatedAt;
        END;

        CLOSE PaymentCursor;
        DEALLOCATE PaymentCursor;

        INSERT INTO dbo.FruitSellerMigrationHistory (MigrationName)
        VALUES (N'001_CreateSalePayments_And_MigrateLegacyPayments');
    END;

    COMMIT TRANSACTION;
END TRY
BEGIN CATCH
    IF CURSOR_STATUS('local', 'PaymentCursor') >= 0 CLOSE PaymentCursor;
    IF CURSOR_STATUS('local', 'PaymentCursor') >= -1 DEALLOCATE PaymentCursor;
    IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
    THROW;
END CATCH;

-- Verification: sale-level payment status.
SELECT s.SaleId, sh.ShopName, s.SaleDate, f.FruitName, s.BoxQuantity,
       CAST(COALESCE(s.TotalAmount, s.BoxQuantity * s.PricePerBox) AS DECIMAL(19,2)) AS TotalAmount,
       CAST(COALESCE(SUM(sp.Amount), 0) AS DECIMAL(19,2)) AS PaidAmount,
       CAST(COALESCE(s.TotalAmount, s.BoxQuantity * s.PricePerBox) - COALESCE(SUM(sp.Amount), 0) AS DECIMAL(19,2)) AS OutstandingAmount,
       CASE WHEN COALESCE(SUM(sp.Amount), 0) >= COALESCE(s.TotalAmount, s.BoxQuantity * s.PricePerBox) THEN N'Paid'
            WHEN COALESCE(SUM(sp.Amount), 0) = 0 THEN N'Unpaid' ELSE N'Partially paid' END AS PaymentStatus
FROM dbo.Sales s
JOIN dbo.Shops sh ON sh.ShopId = s.ShopId
JOIN dbo.Fruits f ON f.FruitId = s.FruitId
LEFT JOIN dbo.SalePayments sp ON sp.SaleId = s.SaleId
GROUP BY s.SaleId, sh.ShopName, s.SaleDate, f.FruitName, s.BoxQuantity, s.TotalAmount, s.PricePerBox
ORDER BY s.SaleDate, s.SaleId;

-- Verification: payment amounts not allocated to sales (opening-balance settlement or excess).
SELECT p.PaymentId, sh.ShopName, p.PaymentDate, p.Amount AS LegacyPaymentAmount,
       COALESCE(SUM(sp.Amount), 0) AS AllocatedToSales,
       p.Amount - COALESCE(SUM(sp.Amount), 0) AS NotAllocatedToSales
FROM dbo.Payments p
JOIN dbo.Shops sh ON sh.ShopId = p.ShopId
LEFT JOIN dbo.SalePayments sp ON sp.LegacyPaymentId = p.PaymentId
GROUP BY p.PaymentId, sh.ShopName, p.PaymentDate, p.Amount
HAVING p.Amount > COALESCE(SUM(sp.Amount), 0)
ORDER BY p.PaymentDate, p.PaymentId;

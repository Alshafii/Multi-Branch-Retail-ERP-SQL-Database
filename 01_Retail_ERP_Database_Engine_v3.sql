/* ============================================================================
   PROJECT: Multi-Branch Retail ERP & POS Inventory Database Engine
   AUTHOR:  Abdallah Al-Shafii
   ENGINE:  Microsoft SQL Server (T-SQL)
   PURPOSE: Enterprise database schema, ACID POS transaction processing, 
            automated low-stock triggers, and executive KPI reporting views.
   ============================================================================ */

USE master;
GO

IF DB_ID('RetailERP_DB') IS NOT NULL
BEGIN
    ALTER DATABASE RetailERP_DB SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE RetailERP_DB;
END
GO

CREATE DATABASE RetailERP_DB;
GO

USE RetailERP_DB;
GO

SET NOCOUNT ON;
GO

/* ============================================================================
   1. CORE SCHEMA DEFINITION (3NF Normalized Tables)
   ============================================================================ */

-- 1.1 Branches & Warehouses
CREATE TABLE dbo.Branches (
    BranchID        INT IDENTITY(1,1) PRIMARY KEY,
    BranchCode      VARCHAR(15)   NOT NULL UNIQUE,
    BranchName      NVARCHAR(100) NOT NULL,
    City            NVARCHAR(50)  NOT NULL,
    BranchType      VARCHAR(20)   NOT NULL CHECK (BranchType IN ('HQ_Warehouse', 'Retail_Store', 'Outlet')),
    ManagerName     NVARCHAR(100) NOT NULL,
    IsActive        BIT           NOT NULL DEFAULT 1,
    CreatedAt       DATETIME2     NOT NULL DEFAULT SYSDATETIME()
);
GO

-- 1.2 Apparel & Product Catalog (SKU-level tracking for Size & Color)
CREATE TABLE dbo.Products (
    ProductID       INT IDENTITY(1,1) PRIMARY KEY,
    SKU             VARCHAR(30)   NOT NULL UNIQUE,
    ProductName     NVARCHAR(150) NOT NULL,
    Category        NVARCHAR(50)  NOT NULL,
    Season          VARCHAR(20)   NOT NULL CHECK (Season IN ('Winter', 'Summer', 'All-Season')),
    Size            VARCHAR(10)   NOT NULL,
    Color           NVARCHAR(30)  NOT NULL,
    UnitCost        DECIMAL(10,2) NOT NULL CHECK (UnitCost > 0),
    UnitPrice       DECIMAL(10,2) NOT NULL,
    IsActive        BIT           NOT NULL DEFAULT 1,
    CONSTRAINT CK_Products_PriceGTECost CHECK (UnitPrice >= UnitCost)
);
GO

-- 1.3 Multi-Branch Inventory Matrix
CREATE TABLE dbo.BranchInventory (
    InventoryID      INT IDENTITY(1,1) PRIMARY KEY,
    BranchID         INT NOT NULL FOREIGN KEY REFERENCES dbo.Branches(BranchID),
    ProductID        INT NOT NULL FOREIGN KEY REFERENCES dbo.Products(ProductID),
    QuantityOnHand   INT NOT NULL CHECK (QuantityOnHand >= 0),
    ReorderThreshold INT NOT NULL DEFAULT 5,
    LastUpdated      DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    CONSTRAINT UQ_Branch_Product UNIQUE (BranchID, ProductID)
);
GO

-- 1.4 POS Sales Invoices (Headers)
CREATE TABLE dbo.SalesInvoices (
    InvoiceID       INT IDENTITY(50001,1) PRIMARY KEY,
    InvoiceNumber   VARCHAR(30)   NOT NULL UNIQUE,
    BranchID        INT           NOT NULL FOREIGN KEY REFERENCES dbo.Branches(BranchID),
    CashierTerminal VARCHAR(20)   NOT NULL,
    PaymentMethod   VARCHAR(20)   NOT NULL CHECK (PaymentMethod IN ('Cash', 'Visa', 'InstaPay', 'E-Wallet')),
    GrossAmount     DECIMAL(12,2) NOT NULL,
    DiscountAmount  DECIMAL(12,2) NOT NULL DEFAULT 0.00,
    NetAmount       AS (GrossAmount - DiscountAmount) PERSISTED,
    TransactionDate DATETIME2     NOT NULL DEFAULT SYSDATETIME()
);
GO

-- 1.5 POS Sales Line Items (Details)
CREATE TABLE dbo.SalesInvoiceItems (
    InvoiceItemID   INT IDENTITY(1,1) PRIMARY KEY,
    InvoiceID       INT           NOT NULL FOREIGN KEY REFERENCES dbo.SalesInvoices(InvoiceID),
    ProductID       INT           NOT NULL FOREIGN KEY REFERENCES dbo.Products(ProductID),
    QuantitySold    INT           NOT NULL CHECK (QuantitySold > 0),
    UnitPrice       DECIMAL(10,2) NOT NULL,
    LineTotal       AS (QuantitySold * UnitPrice) PERSISTED
);
GO

-- 1.6 Automated Warehouse Replenishment Alerts
CREATE TABLE dbo.StockAlerts (
    AlertID         INT IDENTITY(1,1) PRIMARY KEY,
    BranchID        INT           NOT NULL FOREIGN KEY REFERENCES dbo.Branches(BranchID),
    ProductID       INT           NOT NULL FOREIGN KEY REFERENCES dbo.Products(ProductID),
    CurrentStock    INT           NOT NULL,
    ThresholdLevel  INT           NOT NULL,
    AlertSeverity   VARCHAR(20)   NOT NULL,
    AlertMessage    NVARCHAR(250) NOT NULL,
    AlertTimestamp  DATETIME2     NOT NULL DEFAULT SYSDATETIME(),
    IsResolved      BIT           NOT NULL DEFAULT 0
);
GO

/* ============================================================================
   2. AUTOMATED TRIGGER: Low-Stock Warehouse Replenishment Alert
   ============================================================================ */
CREATE TRIGGER dbo.trg_AutoLowStockAlert
ON dbo.BranchInventory
AFTER UPDATE
AS
BEGIN
    SET NOCOUNT ON;

    INSERT INTO dbo.StockAlerts (
        BranchID, ProductID, CurrentStock, ThresholdLevel, AlertSeverity, AlertMessage
    )
    SELECT 
        i.BranchID,
        i.ProductID,
        i.QuantityOnHand,
        i.ReorderThreshold,
        CASE WHEN i.QuantityOnHand = 0 THEN 'CRITICAL (OUT OF STOCK)' ELSE 'HIGH (LOW STOCK)' END,
        CONCAT('AUTO-REPLENISH: SKU [', p.SKU, '] at [', b.BranchName, '] dropped to ', i.QuantityOnHand, ' units (Min: ', i.ReorderThreshold, ').')
    FROM inserted i
    INNER JOIN deleted d ON i.InventoryID = d.InventoryID
    INNER JOIN dbo.Branches b ON i.BranchID = b.BranchID
    INNER JOIN dbo.Products p ON i.ProductID = p.ProductID
    WHERE i.QuantityOnHand <= i.ReorderThreshold
      AND d.QuantityOnHand > i.ReorderThreshold;
END;
GO

/* ============================================================================
   3. ACID STORED PROCEDURE: Real-Time POS Checkout & Stock Deduction
   ============================================================================ */
CREATE PROCEDURE dbo.usp_ProcessPOSSale
    @BranchID        INT,
    @CashierTerminal VARCHAR(20),
    @PaymentMethod   VARCHAR(20),
    @ProductID       INT,
    @Quantity        INT,
    @DiscountAmount  DECIMAL(12,2) = 0.00
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @CurrentStock INT;
    DECLARE @UnitPrice    DECIMAL(10,2);
    DECLARE @GrossAmount  DECIMAL(12,2);
    DECLARE @InvoiceID    INT;
    DECLARE @InvoiceNo    VARCHAR(30);

    BEGIN TRY
        BEGIN TRANSACTION;

        -- Lock inventory row (UPDLOCK, HOLDLOCK) to prevent concurrent cashier overselling
        SELECT @CurrentStock = QuantityOnHand
        FROM dbo.BranchInventory WITH (UPDLOCK, HOLDLOCK)
        WHERE BranchID = @BranchID AND ProductID = @ProductID;

        IF @CurrentStock IS NULL OR @CurrentStock < @Quantity
        BEGIN
            RAISERROR('POS Transaction Aborted: Insufficient branch inventory for requested SKU.', 16, 1);
        END

        SELECT @UnitPrice = UnitPrice FROM dbo.Products WHERE ProductID = @ProductID;
        SET @GrossAmount = @UnitPrice * @Quantity;
        SET @InvoiceNo = CONCAT('INV-B', @BranchID, '-', FORMAT(SYSDATETIME(), 'yyyyMMdd'), '-', RIGHT(CAST(ABS(CHECKSUM(NEWID())) AS VARCHAR(10)), 4));

        -- 1. Create Invoice Header
        INSERT INTO dbo.SalesInvoices (InvoiceNumber, BranchID, CashierTerminal, PaymentMethod, GrossAmount, DiscountAmount)
        VALUES (@InvoiceNo, @BranchID, @CashierTerminal, @PaymentMethod, @GrossAmount, @DiscountAmount);

        SET @InvoiceID = SCOPE_IDENTITY();

        -- 2. Create Invoice Line Item
        INSERT INTO dbo.SalesInvoiceItems (InvoiceID, ProductID, QuantitySold, UnitPrice)
        VALUES (@InvoiceID, @ProductID, @Quantity, @UnitPrice);

        -- 3. Deduct Stock from Branch (Fires trg_AutoLowStockAlert automatically if below threshold)
        UPDATE dbo.BranchInventory
        SET QuantityOnHand = QuantityOnHand - @Quantity,
            LastUpdated    = SYSDATETIME()
        WHERE BranchID = @BranchID AND ProductID = @ProductID;

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;

        DECLARE @ErrMsg NVARCHAR(4000) = ERROR_MESSAGE();
        RAISERROR(@ErrMsg, 16, 1);
    END CATCH
END;
GO

/* ============================================================================
   4. SEED ENTERPRISE RETAIL DATA (Branches, SKUs, Inventory & POS Sales)
   ============================================================================ */

INSERT INTO dbo.Branches (BranchCode, BranchName, City, BranchType, ManagerName) VALUES
('HQ-WH-01',  'Tanta Central Logistics Warehouse', 'Tanta',      'HQ_Warehouse', 'Eng. Mahmoud Saeed'),
('BR-TNT-01', 'Tanta El-Gaish St. Flagship Store', 'Tanta',      'Retail_Store', 'Ahmed El-Shazly'),
('BR-CAI-01', 'Cairo City Stars Mall Branch',      'Cairo',      'Retail_Store', 'Karim Adel'),
('BR-ALX-01', 'Alexandria San Stefano Branch',     'Alexandria', 'Retail_Store', 'Omar Hassan'),
('BR-MNS-01', 'Mansoura Gomhoria St. Branch',      'Mansoura',   'Retail_Store', 'Mostafa Tarek');

INSERT INTO dbo.Products (SKU, ProductName, Category, Season, Size, Color, UnitCost, UnitPrice) VALUES
('TT-JKT-BLK-XL', 'Waterproof Puffer Winter Jacket', 'Outerwear', 'Winter',     'XL', 'Jet Black',   850.00, 1450.00),
('TT-HOD-GRY-L',  'Heavyweight Fleece Graphic Hoodie','Tops',      'Winter',     'L',  'Heather Grey',420.00,  750.00),
('TT-JNS-BLU-34', 'Slim-Fit Stretch Denim Jeans',     'Bottoms',   'All-Season', '34', 'Indigo Blue', 380.00,  680.00),
('TT-POL-NVY-M',  'Classic Pique Cotton Polo Shirt',  'Tops',      'Summer',     'M',  'Navy Blue',   240.00,  450.00),
('TT-SWT-OLV-XL', 'Cargo Jogger Sweatpants',          'Bottoms',   'Winter',     'XL', 'Olive Green', 310.00,  580.00),
('TT-SHOE-WHT-43','Urban Leather Casual Sneakers',    'Footwear',  'All-Season', '43', 'Pure White',  550.00,  990.00);

INSERT INTO dbo.BranchInventory (BranchID, ProductID, QuantityOnHand, ReorderThreshold) VALUES
-- HQ Warehouse Stock
(1, 1, 450, 50), (1, 2, 600, 50), (1, 3, 800, 80), (1, 4, 500, 50), (1, 5, 550, 50), (1, 6, 300, 40),
-- Tanta Flagship Store
(2, 1, 7, 5),    (2, 2, 24, 8),   (2, 3, 35, 10),  (2, 4, 18, 6),   (2, 5, 6, 5),    (2, 6, 15, 5),
-- Cairo City Stars Branch
(3, 1, 8, 5),    (3, 2, 30, 10),  (3, 3, 40, 10),  (3, 4, 22, 8),   (3, 5, 19, 6),   (3, 6, 6, 5),
-- Alexandria San Stefano Branch
(4, 1, 14, 5),   (4, 2, 7, 6),    (4, 3, 28, 8),   (4, 5, 16, 5),   (4, 6, 12, 5),
-- Mansoura Branch
(5, 1, 11, 5),   (5, 2, 19, 6),   (5, 3, 25, 8),   (5, 4, 15, 5),   (5, 5, 14, 5);
GO

-- Simulate Live Multi-Branch POS Cashier Transactions across Egypt
EXEC dbo.usp_ProcessPOSSale @BranchID = 2, @CashierTerminal = 'POS-TNT-01', @PaymentMethod = 'Visa',     @ProductID = 1, @Quantity = 3, @DiscountAmount = 150.00; -- Drops Tanta Jacket stock from 7 -> 4 (Triggers Alert!)
EXEC dbo.usp_ProcessPOSSale @BranchID = 2, @CashierTerminal = 'POS-TNT-02', @PaymentMethod = 'Cash',     @ProductID = 5, @Quantity = 2, @DiscountAmount = 0.00;   -- Drops Tanta Cargo Jogger from 6 -> 4 (Triggers Alert!)
EXEC dbo.usp_ProcessPOSSale @BranchID = 3, @CashierTerminal = 'POS-CAI-01', @PaymentMethod = 'InstaPay', @ProductID = 1, @Quantity = 4, @DiscountAmount = 200.00; -- Drops Cairo Jacket stock from 8 -> 4 (Triggers Alert!)
EXEC dbo.usp_ProcessPOSSale @BranchID = 3, @CashierTerminal = 'POS-CAI-02', @PaymentMethod = 'Visa',     @ProductID = 6, @Quantity = 3, @DiscountAmount = 90.00;  -- Drops Cairo Sneakers from 6 -> 3 (Triggers Alert!)
EXEC dbo.usp_ProcessPOSSale @BranchID = 4, @CashierTerminal = 'POS-ALX-01', @PaymentMethod = 'Cash',     @ProductID = 2, @Quantity = 3, @DiscountAmount = 50.00;  -- Drops Alex Hoodie from 7 -> 4 (Triggers Alert!)
EXEC dbo.usp_ProcessPOSSale @BranchID = 4, @CashierTerminal = 'POS-ALX-02', @PaymentMethod = 'Visa',     @ProductID = 3, @Quantity = 5, @DiscountAmount = 100.00;
EXEC dbo.usp_ProcessPOSSale @BranchID = 5, @CashierTerminal = 'POS-MNS-01', @PaymentMethod = 'Cash',     @ProductID = 1, @Quantity = 2, @DiscountAmount = 0.00;
EXEC dbo.usp_ProcessPOSSale @BranchID = 2, @CashierTerminal = 'POS-TNT-01', @PaymentMethod = 'E-Wallet', @ProductID = 3, @Quantity = 4, @DiscountAmount = 120.00;
GO

/* ============================================================================
   5. EXECUTIVE DASHBOARD OUTPUTS (3 Clean Tables for SSMS Results Grid)
   ============================================================================ */

-- RESULT GRID 1: Executive Branch Sales & Profit Performance Ranking
SELECT 
    RANK() OVER (ORDER BY SUM(si.NetAmount) DESC) AS [SalesRank],
    b.BranchCode                                  AS [BranchCode],
    b.BranchName                                  AS [BranchName],
    b.City                                        AS [City],
    COUNT(DISTINCT si.InvoiceID)                  AS [TotalInvoices],
    SUM(sii.QuantitySold)                         AS [TotalItemsSold],
    FORMAT(SUM(si.GrossAmount), 'N2') + ' EGP'    AS [GrossRevenue],
    FORMAT(SUM(si.DiscountAmount), 'N2') + ' EGP' AS [TotalDiscounts],
    FORMAT(SUM(si.NetAmount), 'N2') + ' EGP'      AS [NetRevenue],
    FORMAT(SUM(si.NetAmount - (sii.QuantitySold * p.UnitCost)), 'N2') + ' EGP' AS [NetProfit]
FROM dbo.SalesInvoices si
INNER JOIN dbo.Branches b ON si.BranchID = b.BranchID
INNER JOIN dbo.SalesInvoiceItems sii ON si.InvoiceID = sii.InvoiceID
INNER JOIN dbo.Products p ON sii.ProductID = p.ProductID
GROUP BY b.BranchCode, b.BranchName, b.City
ORDER BY SUM(si.NetAmount) DESC;

-- RESULT GRID 2: Detailed Live POS Transaction Log
SELECT 
    si.InvoiceID                                  AS [InvoiceID],
    si.InvoiceNumber                              AS [InvoiceNumber],
    b.City + ' (' + si.CashierTerminal + ')'      AS [POS_Terminal],
    p.SKU                                         AS [SKU_Code],
    p.ProductName + ' (' + p.Size + '/' + p.Color + ')' AS [ItemDescription],
    sii.QuantitySold                              AS [Qty],
    si.PaymentMethod                              AS [Payment],
    FORMAT(si.NetAmount, 'N2') + ' EGP'           AS [NetCharged],
    inv.QuantityOnHand                            AS [RemainingBranchStock],
    FORMAT(si.TransactionDate, 'yyyy-MM-dd HH:mm:ss') AS [Timestamp]
FROM dbo.SalesInvoices si
INNER JOIN dbo.Branches b ON si.BranchID = b.BranchID
INNER JOIN dbo.SalesInvoiceItems sii ON si.InvoiceID = sii.InvoiceID
INNER JOIN dbo.Products p ON sii.ProductID = p.ProductID
INNER JOIN dbo.BranchInventory inv ON si.BranchID = inv.BranchID AND sii.ProductID = inv.ProductID
ORDER BY si.InvoiceID DESC;

-- RESULT GRID 3: Automated Warehouse Low-Stock Replenishment Alerts (Generated by Trigger)
SELECT 
    sa.AlertID                                    AS [AlertID],
    sa.AlertSeverity                              AS [Severity],
    b.BranchCode                                  AS [BranchCode],
    b.BranchName                                  AS [BranchName],
    p.SKU                                         AS [SKU_Code],
    p.ProductName                                 AS [ProductName],
    sa.CurrentStock                               AS [RemainingStock],
    sa.ThresholdLevel                             AS [MinThreshold],
    (sa.ThresholdLevel * 3) - sa.CurrentStock     AS [SuggestedTransferFromHQ],
    sa.AlertMessage                               AS [AutomatedSystemLog]
FROM dbo.StockAlerts sa
INNER JOIN dbo.Branches b ON sa.BranchID = b.BranchID
INNER JOIN dbo.Products p ON sa.ProductID = p.ProductID
ORDER BY sa.CurrentStock ASC, sa.AlertID DESC;
GO

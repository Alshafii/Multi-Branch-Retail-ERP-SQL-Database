# Multi-Branch Retail ERP & POS Database Engine (T-SQL)

An enterprise-grade relational database system engineered in **Microsoft SQL Server (T-SQL)** to manage multi-branch apparel retail operations, real-time Point-of-Sale (POS) billing, warehouse inventory synchronization, and automated stock-replenishment alerts.

## 🏗️ Architecture & Key Engineering Features

1. **Normalized Relational Schema (3NF):**
   - Tracks central HQ warehouses and distributed retail store branches (including branch subnet metadata for IT asset tracking).
   - Manages apparel product variants at the **SKU level** (size, color, season, unit cost, and retail price with margin check constraints).
2. **ACID-Compliant POS Transaction Engine (`usp_ProcessPOSSale`):**
   - Uses explicit transaction blocks (`BEGIN TRAN / COMMIT / ROLLBACK`) with row-level update locks (`UPDLOCK, ROWLOCK`) to prevent race conditions during concurrent cashier checkouts.
   - Automatically verifies real-time branch stock, generates sequential invoice headers/details, and deducts inventory atomically.
3. **Automated Low-Stock Replenishment Trigger (`trg_AfterInventoryUpdate_CheckReorder`):**
   - Monitors branch stock thresholds in real time and automatically logs replenishment requests into `LowStockAlerts` the moment an item drops below its safety threshold.
4. **Executive Analytical Reporting (`vw_BranchSalesPerformance`):**
   - Utilizes Common Table Expressions (CTEs) and Window Functions (`DENSE_RANK()`) to compute net revenue, Cost of Goods Sold (COGS), gross profit margins, and branch rankings.

## 🚀 How to Run
1. Open **SQL Server Management Studio (SSMS)**.
2. Open and execute `01_Retail_ERP_Database_Engine.sql`.
3. Query `SELECT * FROM dbo.vw_BranchSalesPerformance;` and `SELECT * FROM dbo.LowStockAlerts;` to inspect the automated POS transaction and trigger results.
-- Run as a single transaction so a failure leaves no partially built database.
BEGIN;

-- =============================================
-- 1. Foundational Tables
-- =============================================

CREATE TABLE app_user (
    user_id BIGINT GENERATED ALWAYS AS IDENTITY,
    full_name VARCHAR(100) NOT NULL,
    email VARCHAR(255) NOT NULL,
    password_hash TEXT NOT NULL,
    role VARCHAR(20) NOT NULL DEFAULT 'USER',
    account_status VARCHAR(20) NOT NULL DEFAULT 'ACTIVE',
    created_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,

    CONSTRAINT pk_app_user
        PRIMARY KEY (user_id),

    CONSTRAINT chk_app_user_role
        CHECK (role IN ('USER', 'ADMIN')),

    CONSTRAINT chk_app_user_status
        CHECK (account_status IN ('ACTIVE', 'DEACTIVATED', 'SUSPENDED'))
);


CREATE UNIQUE INDEX uq_app_user_email_lower
    ON app_user (LOWER(email));


CREATE TABLE exchange (
    exchange_id BIGINT GENERATED ALWAYS AS IDENTITY,
    exchange_name VARCHAR(100) NOT NULL,
    exchange_code VARCHAR(20) NOT NULL,
    country VARCHAR(100) NOT NULL,
    currency_code CHAR(3) NOT NULL,

    CONSTRAINT pk_exchange
        PRIMARY KEY (exchange_id),

    CONSTRAINT uq_exchange_name
        UNIQUE (exchange_name),

    CONSTRAINT uq_exchange_code
        UNIQUE (exchange_code)
);


CREATE TABLE stock (
    stock_id BIGINT GENERATED ALWAYS AS IDENTITY,
    company_name VARCHAR(200) NOT NULL,
    sector VARCHAR(100),

    CONSTRAINT pk_stock
        PRIMARY KEY (stock_id)
);


-- =============================================
-- 2. MARKET DATA MANAGEMENT
-- =============================================


-- 2.1 INSTRUMENT_LISTING

CREATE TABLE instrument_listing (
    listing_id BIGINT GENERATED ALWAYS AS IDENTITY,
    stock_id BIGINT NOT NULL,
    exchange_id BIGINT NOT NULL,
    listing_symbol VARCHAR(30) NOT NULL,
    listing_date DATE,
    delisting_date DATE,

    CONSTRAINT pk_instrument_listing
        PRIMARY KEY (listing_id),

    CONSTRAINT fk_listing_stock
        FOREIGN KEY (stock_id)
        REFERENCES stock (stock_id)
        ON DELETE RESTRICT
        ON UPDATE RESTRICT,

    CONSTRAINT fk_listing_exchange
        FOREIGN KEY (exchange_id)
        REFERENCES exchange (exchange_id)
        ON DELETE RESTRICT
        ON UPDATE RESTRICT,

    -- A ticker symbol identifies one listing on an exchange, and a stock is
    -- listed at most once per exchange.
    CONSTRAINT uq_listing_exchange_symbol
        UNIQUE (exchange_id, listing_symbol),

    CONSTRAINT uq_listing_stock_exchange
        UNIQUE (stock_id, exchange_id),

    CONSTRAINT chk_listing_dates
        CHECK (
            delisting_date IS NULL
            OR listing_date IS NULL
            OR delisting_date >= listing_date
        )
);


-- 2.2 DATA_IMPORT

CREATE TABLE data_import (
    import_id BIGINT GENERATED ALWAYS AS IDENTITY,
    admin_user_id BIGINT NOT NULL,
    file_name VARCHAR(255) NOT NULL,
    imported_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    total_records INTEGER NOT NULL DEFAULT 0,
    accepted_records INTEGER NOT NULL DEFAULT 0,
    rejected_records INTEGER NOT NULL DEFAULT 0,
    import_status VARCHAR(20) NOT NULL,

    CONSTRAINT pk_data_import
        PRIMARY KEY (import_id),

    CONSTRAINT fk_import_admin
        FOREIGN KEY (admin_user_id)
        REFERENCES app_user (user_id)
        ON DELETE RESTRICT
        ON UPDATE RESTRICT,

    CONSTRAINT chk_import_counts
        CHECK (
            total_records >= 0
            AND accepted_records >= 0
            AND rejected_records >= 0
            AND total_records = accepted_records + rejected_records
        ),

    CONSTRAINT chk_import_status
        CHECK (
            import_status IN (
                'VALIDATING',
                'COMPLETED',
                'PARTIAL',
                'FAILED'
            )
        )
);


-- 2.3 MARKET_DATA

CREATE TABLE market_data (
    market_data_id BIGINT GENERATED ALWAYS AS IDENTITY,
    listing_id BIGINT NOT NULL,
    import_id BIGINT NOT NULL,
    trading_date DATE NOT NULL,
    open_price NUMERIC(18, 4) NOT NULL,
    high_price NUMERIC(18, 4) NOT NULL,
    low_price NUMERIC(18, 4) NOT NULL,
    close_price NUMERIC(18, 4) NOT NULL,
    volume BIGINT NOT NULL,

    CONSTRAINT pk_market_data
        PRIMARY KEY (market_data_id),

    CONSTRAINT fk_market_data_listing
        FOREIGN KEY (listing_id)
        REFERENCES instrument_listing (listing_id)
        ON DELETE RESTRICT
        ON UPDATE RESTRICT,

    CONSTRAINT fk_market_data_import
        FOREIGN KEY (import_id)
        REFERENCES data_import (import_id)
        ON DELETE RESTRICT
        ON UPDATE RESTRICT,

    CONSTRAINT uq_market_data_listing_date
        UNIQUE (listing_id, trading_date),

    CONSTRAINT chk_market_data_prices
        CHECK (
            open_price >= 0
            AND high_price >= 0
            AND low_price >= 0
            AND close_price >= 0
        ),

    CONSTRAINT chk_market_data_ohlc
        CHECK (
            high_price >= low_price
            AND high_price >= open_price
            AND high_price >= close_price
            AND low_price <= open_price
            AND low_price <= close_price
        ),

    CONSTRAINT chk_market_data_volume
        CHECK (volume >= 0)
);


-- 2.4 IMPORT_ERROR

CREATE TABLE import_error (
    error_id BIGINT GENERATED ALWAYS AS IDENTITY,
    import_id BIGINT NOT NULL,
    row_number INTEGER NOT NULL,
    column_name VARCHAR(100),
    error_description TEXT NOT NULL,

    CONSTRAINT pk_import_error
        PRIMARY KEY (error_id),

    CONSTRAINT fk_import_error_import
        FOREIGN KEY (import_id)
        REFERENCES data_import (import_id)
        ON DELETE RESTRICT
        ON UPDATE RESTRICT,

    CONSTRAINT chk_import_error_row
        CHECK (row_number > 0)
);


-- 2.5 MARKET_DATA_CORRECTION

CREATE TABLE market_data_correction (
    correction_id BIGINT GENERATED ALWAYS AS IDENTITY,
    market_data_id BIGINT NOT NULL,
    admin_user_id BIGINT NOT NULL,
    column_name VARCHAR(30) NOT NULL,
    old_value NUMERIC(18, 4) NOT NULL,
    new_value NUMERIC(18, 4) NOT NULL,
    correction_reason TEXT NOT NULL,
    corrected_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,

    CONSTRAINT pk_market_data_correction
        PRIMARY KEY (correction_id),

    CONSTRAINT fk_correction_market_data
        FOREIGN KEY (market_data_id)
        REFERENCES market_data (market_data_id)
        ON DELETE RESTRICT
        ON UPDATE RESTRICT,

    CONSTRAINT fk_correction_admin
        FOREIGN KEY (admin_user_id)
        REFERENCES app_user (user_id)
        ON DELETE RESTRICT
        ON UPDATE RESTRICT,

    CONSTRAINT chk_correction_values_differ
        CHECK (old_value <> new_value),

    CONSTRAINT chk_correction_column
        CHECK (
            column_name IN (
                'open_price',
                'high_price',
                'low_price',
                'close_price',
                'volume'
            )
        )
);

-- =============================================
-- 3. STRATEGY MANAGEMENT
-- =============================================

-- 3.1 TRADING_STRATEGY

CREATE TABLE trading_strategy (
    strategy_id BIGINT GENERATED ALWAYS AS IDENTITY,
    user_id BIGINT NOT NULL,
    strategy_name VARCHAR(150) NOT NULL,
    description TEXT,
    strategy_type VARCHAR(30) NOT NULL,
    strategy_status VARCHAR(20) NOT NULL DEFAULT 'ACTIVE',
    created_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,

    CONSTRAINT pk_trading_strategy
        PRIMARY KEY (strategy_id),

    CONSTRAINT fk_strategy_user
        FOREIGN KEY (user_id)
        REFERENCES app_user (user_id)
        ON DELETE RESTRICT
        ON UPDATE RESTRICT,

    CONSTRAINT uq_strategy_id_user
        UNIQUE (strategy_id, user_id),

    -- A user cannot own two strategies with the same name
    CONSTRAINT uq_strategy_user_name
        UNIQUE (user_id, strategy_name),

    -- The kind of trading rule the backtest engine applies
    CONSTRAINT chk_strategy_type
        CHECK (strategy_type IN ('MA_CROSSOVER', 'RSI_REVERSAL', 'MOMENTUM_BREAKOUT',
                                 'MEAN_REVERSION', 'TREND_FOLLOWING')),

    CONSTRAINT chk_strategy_status
        CHECK (strategy_status IN ('ACTIVE', 'ARCHIVED'))
);

-- 3.2 STRATEGY_VERSION

CREATE TABLE strategy_version (
    version_id BIGINT GENERATED ALWAYS AS IDENTITY,
    strategy_id BIGINT NOT NULL,
    version_number INTEGER NOT NULL,
    parent_version_id BIGINT,
    trading_logic TEXT NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,

    CONSTRAINT pk_strategy_version
        PRIMARY KEY (version_id),

    CONSTRAINT fk_version_strategy
        FOREIGN KEY (strategy_id)
        REFERENCES trading_strategy (strategy_id)
        ON DELETE RESTRICT
        ON UPDATE RESTRICT,

    CONSTRAINT uq_strategy_version_number
        UNIQUE (strategy_id, version_number),

    CONSTRAINT uq_version_id_strategy
        UNIQUE (version_id, strategy_id),

    -- Self-reference: a version is derived from an earlier version of the SAME
    -- strategy (the composite key guarantees the same strategy). NULL = first version.
    CONSTRAINT fk_version_parent
        FOREIGN KEY (parent_version_id, strategy_id)
        REFERENCES strategy_version (version_id, strategy_id)
        ON DELETE RESTRICT
        ON UPDATE RESTRICT,

    CONSTRAINT chk_version_number
        CHECK (version_number > 0),

    -- Only the first version of a strategy has no parent
    CONSTRAINT chk_version_root
        CHECK ((version_number = 1) = (parent_version_id IS NULL)),

    -- A parent is always an earlier row, so the version tree can never loop
    -- (and a version can never be its own parent).
    CONSTRAINT chk_version_parent_earlier
        CHECK (parent_version_id IS NULL OR parent_version_id < version_id)
);

-- 3.3 STRATEGY_PARAMETER (weak entity: identified by its strategy version + name)

CREATE TABLE strategy_parameter (
    version_id BIGINT NOT NULL,
    parameter_name VARCHAR(50) NOT NULL,
    parameter_value NUMERIC(18, 6) NOT NULL,

    CONSTRAINT pk_strategy_parameter
        PRIMARY KEY (version_id, parameter_name),

    CONSTRAINT fk_parameter_version
        FOREIGN KEY (version_id)
        REFERENCES strategy_version (version_id)
        ON DELETE RESTRICT
        ON UPDATE RESTRICT,

    CONSTRAINT chk_parameter_name
        CHECK (parameter_name ~ '^[a-z][a-z0-9_]*$')
);

-- =============================================
-- 4. BACKTEST MANAGEMENT
-- =============================================

-- 4.1 BACKTEST

CREATE TABLE backtest (
    backtest_id BIGINT GENERATED ALWAYS AS IDENTITY,
    user_id BIGINT NOT NULL,
    strategy_id BIGINT NOT NULL,
    version_id BIGINT NOT NULL,
    start_date DATE NOT NULL,
    end_date DATE NOT NULL,
    initial_capital NUMERIC(18, 4) NOT NULL,
    execution_status VARCHAR(20) NOT NULL DEFAULT 'PENDING',
    started_at TIMESTAMPTZ,
    finished_at TIMESTAMPTZ,
    error_details TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,

    CONSTRAINT pk_backtest
        PRIMARY KEY (backtest_id),

    CONSTRAINT fk_backtest_user
        FOREIGN KEY (user_id)
        REFERENCES app_user (user_id)
        ON DELETE RESTRICT
        ON UPDATE RESTRICT,

    CONSTRAINT fk_backtest_strategy_owner
        FOREIGN KEY (strategy_id, user_id)
        REFERENCES trading_strategy (strategy_id, user_id)
        ON DELETE RESTRICT
        ON UPDATE RESTRICT,

    CONSTRAINT fk_backtest_strategy_version
        FOREIGN KEY (version_id, strategy_id)
        REFERENCES strategy_version (version_id, strategy_id)
        ON DELETE RESTRICT
        ON UPDATE RESTRICT,

    CONSTRAINT chk_backtest_dates
        CHECK (start_date < end_date),

    CONSTRAINT chk_backtest_capital
        CHECK (initial_capital > 0),

    CONSTRAINT chk_backtest_status
        CHECK (
            execution_status IN (
                'PENDING',
                'RUNNING',
                'COMPLETED',
                'FAILED'
            )
        ),

    CONSTRAINT chk_backtest_completed_finish
        CHECK (
            execution_status <> 'COMPLETED'
            OR finished_at IS NOT NULL
        ),

    -- Lifecycle: the timestamps and error text must match the status
    CONSTRAINT chk_backtest_lifecycle
        CHECK (
            (execution_status = 'PENDING'
                AND started_at IS NULL AND finished_at IS NULL AND error_details IS NULL)
            OR (execution_status = 'RUNNING'
                AND started_at IS NOT NULL AND finished_at IS NULL AND error_details IS NULL)
            OR (execution_status = 'COMPLETED'
                AND started_at IS NOT NULL AND finished_at IS NOT NULL AND error_details IS NULL)
            OR (execution_status = 'FAILED'
                AND finished_at IS NOT NULL AND error_details IS NOT NULL)
        ),

    CONSTRAINT chk_backtest_finish_time
        CHECK (
            finished_at IS NULL
            OR (
                started_at IS NOT NULL
                AND finished_at >= started_at
            )
        )
);

-- 4.2 BACKTEST_STOCK

CREATE TABLE backtest_stock (
    backtest_id BIGINT NOT NULL,
    listing_id BIGINT NOT NULL,

    CONSTRAINT pk_backtest_stock
        PRIMARY KEY (backtest_id, listing_id),

    CONSTRAINT fk_backtest_stock_backtest
        FOREIGN KEY (backtest_id)
        REFERENCES backtest (backtest_id)
        ON DELETE RESTRICT
        ON UPDATE RESTRICT,

    CONSTRAINT fk_backtest_stock_listing
        FOREIGN KEY (listing_id)
        REFERENCES instrument_listing (listing_id)
        ON DELETE RESTRICT
        ON UPDATE RESTRICT
);

-- 4.3 BACKTEST_CONFIGURATION

CREATE TABLE backtest_configuration (
    backtest_id BIGINT NOT NULL,
    transaction_cost_rate NUMERIC(10, 6) NOT NULL,
    slippage_rate NUMERIC(10, 6) NOT NULL,
    risk_free_rate_annual NUMERIC(10, 6) NOT NULL,
    execution_model VARCHAR(30) NOT NULL DEFAULT 'NEXT_DAY_OPEN',

    CONSTRAINT pk_backtest_configuration
        PRIMARY KEY (backtest_id),

    CONSTRAINT fk_configuration_backtest
        FOREIGN KEY (backtest_id)
        REFERENCES backtest (backtest_id)
        ON DELETE RESTRICT
        ON UPDATE RESTRICT,

    CONSTRAINT chk_transaction_cost_rate
        CHECK (transaction_cost_rate >= 0),

    CONSTRAINT chk_slippage_rate
        CHECK (slippage_rate >= 0 AND slippage_rate < 1),

    CONSTRAINT chk_execution_model
        CHECK (execution_model = 'NEXT_DAY_OPEN')
);

-- =============================================
-- 5. SIMULATION EXECUTION AND PORTFOLIO MANAGEMENT
-- =============================================

-- 5.1 TRADING_SIGNAL

CREATE TABLE trading_signal (
    signal_id BIGINT GENERATED ALWAYS AS IDENTITY,
    backtest_id BIGINT NOT NULL,
    listing_id BIGINT NOT NULL,
    signal_type VARCHAR(10) NOT NULL,
    signal_time DATE NOT NULL,
    signal_details TEXT,

    CONSTRAINT pk_trading_signal
        PRIMARY KEY (signal_id),

    CONSTRAINT fk_signal_backtest
        FOREIGN KEY (backtest_id)
        REFERENCES backtest (backtest_id)
        ON DELETE RESTRICT
        ON UPDATE RESTRICT,

    CONSTRAINT fk_signal_listing
        FOREIGN KEY (listing_id)
        REFERENCES instrument_listing (listing_id)
        ON DELETE RESTRICT
        ON UPDATE RESTRICT,

    CONSTRAINT fk_signal_backtest_stock
        FOREIGN KEY (backtest_id, listing_id)
        REFERENCES backtest_stock (backtest_id, listing_id)
        ON DELETE RESTRICT
        ON UPDATE RESTRICT,

    CONSTRAINT uq_signal_id_type
        UNIQUE (signal_id, signal_type),

    CONSTRAINT chk_signal_type
        CHECK (signal_type IN ('BUY', 'SELL'))
);

-- 5.2 SIMULATED_ORDER

CREATE TABLE simulated_order (
    order_id BIGINT GENERATED ALWAYS AS IDENTITY,
    signal_id BIGINT NOT NULL,
    order_type VARCHAR(20) NOT NULL DEFAULT 'MARKET',
    order_side VARCHAR(10) NOT NULL,
    quantity BIGINT NOT NULL,
    order_status VARCHAR(20) NOT NULL DEFAULT 'PENDING',
    created_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,

    CONSTRAINT pk_simulated_order
        PRIMARY KEY (order_id),

    CONSTRAINT fk_order_signal_side
        FOREIGN KEY (signal_id, order_side)
        REFERENCES trading_signal (signal_id, signal_type)
        ON DELETE RESTRICT
        ON UPDATE RESTRICT,

    CONSTRAINT chk_order_type
        CHECK (order_type = 'MARKET'),

    CONSTRAINT chk_order_side
        CHECK (order_side IN ('BUY', 'SELL')),

    CONSTRAINT chk_order_quantity
        CHECK (quantity > 0),

    CONSTRAINT chk_order_status
        CHECK (
            order_status IN (
                'PENDING',
                'FILLED',
                'REJECTED',
                'CANCELLED'
            )
        )
);

-- 5.3 SIMULATED_TRADE

CREATE TABLE simulated_trade (
    trade_id BIGINT GENERATED ALWAYS AS IDENTITY,
    order_id BIGINT NOT NULL,
    executed_quantity BIGINT NOT NULL,
    execution_price NUMERIC(18, 4) NOT NULL,
    execution_time TIMESTAMPTZ NOT NULL,
    transaction_cost NUMERIC(18, 4) NOT NULL DEFAULT 0,

    CONSTRAINT pk_simulated_trade
        PRIMARY KEY (trade_id),

    CONSTRAINT fk_trade_order
        FOREIGN KEY (order_id)
        REFERENCES simulated_order (order_id)
        ON DELETE RESTRICT
        ON UPDATE RESTRICT,

    CONSTRAINT uq_trade_order
        UNIQUE (order_id),

    CONSTRAINT chk_trade_quantity
        CHECK (executed_quantity > 0),

    CONSTRAINT chk_trade_price
        CHECK (execution_price > 0),

    CONSTRAINT chk_trade_transaction_cost
        CHECK (transaction_cost >= 0)
);

-- 5.4 PORTFOLIO_RECORD

CREATE TABLE portfolio_record (
    portfolio_record_id BIGINT GENERATED ALWAYS AS IDENTITY,
    backtest_id BIGINT NOT NULL,
    cash_balance NUMERIC(18, 4) NOT NULL,
    invested_value NUMERIC(18, 4) NOT NULL,
    recorded_at TIMESTAMPTZ NOT NULL,

    CONSTRAINT pk_portfolio_record
        PRIMARY KEY (portfolio_record_id),

    CONSTRAINT fk_portfolio_backtest
        FOREIGN KEY (backtest_id)
        REFERENCES backtest (backtest_id)
        ON DELETE RESTRICT
        ON UPDATE RESTRICT,

    CONSTRAINT uq_portfolio_snapshot
        UNIQUE (backtest_id, recorded_at),

    CONSTRAINT chk_portfolio_balances
        CHECK (
            cash_balance >= 0
            AND invested_value >= 0
        )
);

-- 5.5 POSITION

CREATE TABLE position (
    position_id BIGINT GENERATED ALWAYS AS IDENTITY,
    backtest_id BIGINT NOT NULL,
    listing_id BIGINT NOT NULL,
    quantity BIGINT NOT NULL,
    average_price NUMERIC(18, 4) NOT NULL,
    market_price NUMERIC(18, 4) NOT NULL,
    recorded_at TIMESTAMPTZ NOT NULL,

    CONSTRAINT pk_position
        PRIMARY KEY (position_id),

    CONSTRAINT fk_position_backtest
        FOREIGN KEY (backtest_id)
        REFERENCES backtest (backtest_id)
        ON DELETE RESTRICT
        ON UPDATE RESTRICT,

    CONSTRAINT fk_position_listing
        FOREIGN KEY (listing_id)
        REFERENCES instrument_listing (listing_id)
        ON DELETE RESTRICT
        ON UPDATE RESTRICT,

    CONSTRAINT fk_position_backtest_stock
        FOREIGN KEY (backtest_id, listing_id)
        REFERENCES backtest_stock (backtest_id, listing_id)
        ON DELETE RESTRICT
        ON UPDATE RESTRICT,

    -- Every position row belongs to the portfolio snapshot taken at the same moment
    CONSTRAINT fk_position_portfolio_snapshot
        FOREIGN KEY (backtest_id, recorded_at)
        REFERENCES portfolio_record (backtest_id, recorded_at)
        ON DELETE RESTRICT
        ON UPDATE RESTRICT,

    CONSTRAINT uq_position_snapshot
        UNIQUE (backtest_id, listing_id, recorded_at),

    CONSTRAINT chk_position_quantity
        CHECK (quantity >= 0),

    CONSTRAINT chk_position_prices
        CHECK (
            average_price >= 0
            AND market_price >= 0
        )
);


-- =============================================
-- 6. PERFORMANCE AND RISK ANALYSIS
-- =============================================

-- 6.1 PERFORMANCE_METRIC

CREATE TABLE performance_metric (
    metric_id BIGINT GENERATED ALWAYS AS IDENTITY,
    backtest_id BIGINT NOT NULL,
    listing_id BIGINT,
    metric_name VARCHAR(50) NOT NULL,
    metric_value NUMERIC(20, 8) NOT NULL,
    calculated_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,

    CONSTRAINT pk_performance_metric
        PRIMARY KEY (metric_id),

    CONSTRAINT fk_metric_backtest
        FOREIGN KEY (backtest_id)
        REFERENCES backtest (backtest_id)
        ON DELETE RESTRICT
        ON UPDATE RESTRICT,

    CONSTRAINT fk_metric_backtest_stock
        FOREIGN KEY (backtest_id, listing_id)
        REFERENCES backtest_stock (backtest_id, listing_id)
        ON DELETE RESTRICT
        ON UPDATE RESTRICT,

    CONSTRAINT chk_metric_ratio_range
        CHECK (
            metric_name NOT IN ('WIN_RATE', 'MAX_DRAWDOWN')
            OR metric_value BETWEEN 0 AND 1
        ),

    CONSTRAINT chk_metric_name
        CHECK (
            metric_name IN (
                'TOTAL_RETURN',
                'ANNUALIZED_RETURN',
                'SHARPE_RATIO',
                'MAX_DRAWDOWN',
                'WIN_RATE',
                'TOTAL_PROFIT_LOSS'
            )
        )
);

-- One portfolio-level record per metric per backtest

CREATE UNIQUE INDEX uq_metric_portfolio
    ON performance_metric (backtest_id, metric_name)
    WHERE listing_id IS NULL;


-- One stock-level record per metric per listing per backtest

CREATE UNIQUE INDEX uq_metric_stock
    ON performance_metric (backtest_id, listing_id, metric_name)
    WHERE listing_id IS NOT NULL;

-- 6.2 RISK_LIMIT

CREATE TABLE risk_limit (
    risk_limit_id BIGINT GENERATED ALWAYS AS IDENTITY,
    backtest_id BIGINT NOT NULL,
    limit_type VARCHAR(40) NOT NULL,
    threshold_value NUMERIC(10, 6) NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,

    CONSTRAINT pk_risk_limit
        PRIMARY KEY (risk_limit_id),

    CONSTRAINT fk_risk_limit_backtest
        FOREIGN KEY (backtest_id)
        REFERENCES backtest (backtest_id)
        ON DELETE RESTRICT
        ON UPDATE RESTRICT,

    CONSTRAINT uq_risk_limit_type
        UNIQUE (backtest_id, limit_type),

    CONSTRAINT uq_risk_limit_backtest
        UNIQUE (risk_limit_id, backtest_id),

    CONSTRAINT chk_risk_limit_type
        CHECK (
            limit_type IN (
                'MAX_DRAWDOWN',
                'MAX_DAILY_LOSS',
                'MAX_POSITION_ALLOCATION'
            )
        ),

    CONSTRAINT chk_risk_limit_threshold
        CHECK (
            threshold_value > 0
            AND threshold_value <= 1
        )
);

-- 6.3 RISK_BREACH

CREATE TABLE risk_breach (
    breach_id BIGINT GENERATED ALWAYS AS IDENTITY,
    risk_limit_id BIGINT NOT NULL,
    backtest_id BIGINT NOT NULL,
    listing_id BIGINT,
    observed_value NUMERIC(10, 6) NOT NULL,
    breach_time TIMESTAMPTZ NOT NULL,
    resolved_at TIMESTAMPTZ,
    description TEXT,

    CONSTRAINT pk_risk_breach
        PRIMARY KEY (breach_id),

    -- The breach belongs to a limit of the same backtest ...
    CONSTRAINT fk_breach_risk_limit
        FOREIGN KEY (risk_limit_id, backtest_id)
        REFERENCES risk_limit (risk_limit_id, backtest_id)
        ON DELETE RESTRICT
        ON UPDATE RESTRICT,

    -- ... and, when it concerns one stock (e.g. position allocation), to a stock
    -- selected in that backtest. NULL listing = portfolio-level breach (MATCH SIMPLE).
    CONSTRAINT fk_breach_backtest_stock
        FOREIGN KEY (backtest_id, listing_id)
        REFERENCES backtest_stock (backtest_id, listing_id)
        ON DELETE RESTRICT
        ON UPDATE RESTRICT,

    CONSTRAINT chk_breach_resolution_time
        CHECK (
            resolved_at IS NULL
            OR resolved_at > breach_time
        )
);

-- Allow only one active breach per risk limit

CREATE UNIQUE INDEX uq_risk_breach_active
    ON risk_breach (risk_limit_id, COALESCE(listing_id, 0))
    WHERE resolved_at IS NULL;


-- =============================================
-- 7. SUPPORTING INDEXES FOR FOREIGN KEYS
-- (PostgreSQL does not create these automatically)
-- =============================================

CREATE INDEX ix_listing_stock ON instrument_listing (stock_id);
CREATE INDEX ix_listing_exchange ON instrument_listing (exchange_id);
CREATE INDEX ix_data_import_admin ON data_import (admin_user_id);
CREATE INDEX ix_market_data_import ON market_data (import_id);
CREATE INDEX ix_import_error_import ON import_error (import_id);
CREATE INDEX ix_correction_market_data ON market_data_correction (market_data_id);
CREATE INDEX ix_correction_admin ON market_data_correction (admin_user_id);
CREATE INDEX ix_strategy_user ON trading_strategy (user_id);
CREATE INDEX ix_backtest_user ON backtest (user_id);
CREATE INDEX ix_backtest_strategy ON backtest (strategy_id);
CREATE INDEX ix_backtest_version ON backtest (version_id);
CREATE INDEX ix_backtest_stock_listing ON backtest_stock (listing_id);
CREATE INDEX ix_signal_backtest_listing ON trading_signal (backtest_id, listing_id);
CREATE INDEX ix_signal_listing ON trading_signal (listing_id);
CREATE INDEX ix_order_signal ON simulated_order (signal_id);
CREATE INDEX ix_position_listing ON position (listing_id);
CREATE INDEX ix_metric_backtest_listing ON performance_metric (backtest_id, listing_id);
CREATE INDEX ix_breach_risk_limit ON risk_breach (risk_limit_id);
CREATE INDEX ix_breach_backtest_listing ON risk_breach (backtest_id, listing_id);
CREATE INDEX ix_version_parent ON strategy_version (parent_version_id);


-- SEED DATA: FOUNDATION

-- Insert users (3 administrators, 26 active traders, 2 suspended, 1 deactivated)

INSERT INTO app_user (full_name, email, password_hash, role, account_status)
VALUES
    ('System Administrator', 'admin@example.com', 'synthetic_hash_001', 'ADMIN', 'ACTIVE'),
    ('Ali Khan', 'ali@example.com', 'synthetic_hash_002', 'USER', 'ACTIVE'),
    ('Ahmed Raza', 'ahmed@example.com', 'synthetic_hash_003', 'USER', 'ACTIVE'),
    ('Sara Ahmed', 'sara@example.com', 'synthetic_hash_004', 'USER', 'ACTIVE'),
    ('Usman Malik', 'usman@example.com', 'synthetic_hash_005', 'USER', 'ACTIVE'),
    ('Hira Sheikh', 'hira@example.com', 'synthetic_hash_006', 'ADMIN', 'ACTIVE'),
    ('Bilal Chaudhry', 'bilal@example.com', 'synthetic_hash_007', 'ADMIN', 'ACTIVE'),
    ('Ayesha Siddiqui', 'ayesha@example.com', 'synthetic_hash_008', 'USER', 'ACTIVE'),
    ('Zain Abbas', 'zain@example.com', 'synthetic_hash_009', 'USER', 'ACTIVE'),
    ('Fatima Noor', 'fatima@example.com', 'synthetic_hash_010', 'USER', 'ACTIVE'),
    ('Hamza Qureshi', 'hamza@example.com', 'synthetic_hash_011', 'USER', 'ACTIVE'),
    ('Mariam Iqbal', 'mariam@example.com', 'synthetic_hash_012', 'USER', 'ACTIVE'),
    ('Omar Farooq', 'omar@example.com', 'synthetic_hash_013', 'USER', 'ACTIVE'),
    ('Noor Fatima', 'noor@example.com', 'synthetic_hash_014', 'USER', 'ACTIVE'),
    ('Taha Anwar', 'taha@example.com', 'synthetic_hash_015', 'USER', 'ACTIVE'),
    ('Iqra Javed', 'iqra@example.com', 'synthetic_hash_016', 'USER', 'ACTIVE'),
    ('Saad Hussain', 'saad@example.com', 'synthetic_hash_017', 'USER', 'ACTIVE'),
    ('Rabia Aslam', 'rabia@example.com', 'synthetic_hash_018', 'USER', 'ACTIVE'),
    ('Danish Mehmood', 'danish@example.com', 'synthetic_hash_019', 'USER', 'ACTIVE'),
    ('Hina Tariq', 'hina@example.com', 'synthetic_hash_020', 'USER', 'ACTIVE'),
    ('Faisal Rehman', 'faisal@example.com', 'synthetic_hash_021', 'USER', 'ACTIVE'),
    ('Maham Ali', 'maham@example.com', 'synthetic_hash_022', 'USER', 'ACTIVE'),
    ('Junaid Akhtar', 'junaid@example.com', 'synthetic_hash_023', 'USER', 'ACTIVE'),
    ('Sana Butt', 'sana@example.com', 'synthetic_hash_024', 'USER', 'ACTIVE'),
    ('Kamran Yousuf', 'kamran@example.com', 'synthetic_hash_025', 'USER', 'SUSPENDED'),
    ('Laiba Khan', 'laiba@example.com', 'synthetic_hash_026', 'USER', 'ACTIVE'),
    ('Adeel Shah', 'adeel@example.com', 'synthetic_hash_027', 'USER', 'ACTIVE'),
    ('Mehwish Rauf', 'mehwish@example.com', 'synthetic_hash_028', 'USER', 'SUSPENDED'),
    ('Shahzaib Ghani', 'shahzaib@example.com', 'synthetic_hash_029', 'USER', 'DEACTIVATED'),
    ('Amna Waheed', 'amna@example.com', 'synthetic_hash_030', 'USER', 'ACTIVE');

-- Insert exchange

INSERT INTO exchange (exchange_name, exchange_code, country, currency_code)
VALUES ('Pakistan Stock Exchange', 'PSX', 'Pakistan', 'PKR');

-- Insert stocks and their PSX listings

INSERT INTO stock (company_name, sector)
VALUES
    ('Habib Bank Limited', 'Banking'),
    ('Meezan Bank Limited', 'Banking'),
    ('MCB Bank Limited', 'Banking'),
    ('United Bank Limited', 'Banking'),
    ('Bank Alfalah Limited', 'Banking'),
    ('Oil and Gas Development Company Limited', 'Oil and Gas'),
    ('Pakistan Petroleum Limited', 'Oil and Gas'),
    ('Pakistan State Oil Company Limited', 'Oil and Gas'),
    ('Mari Petroleum Company Limited', 'Oil and Gas'),
    ('Lucky Cement Limited', 'Cement'),
    ('D. G. Khan Cement Company Limited', 'Cement'),
    ('Maple Leaf Cement Factory Limited', 'Cement'),
    ('Fauji Cement Company Limited', 'Cement'),
    ('Fauji Fertilizer Company Limited', 'Fertilizer'),
    ('Engro Fertilizers Limited', 'Fertilizer'),
    ('Engro Holdings Limited', 'Conglomerate'),
    ('The Hub Power Company Limited', 'Power'),
    ('Kot Addu Power Company Limited', 'Power'),
    ('Systems Limited', 'Technology'),
    ('TRG Pakistan Limited', 'Technology'),
    ('NetSol Technologies Limited', 'Technology'),
    ('Interloop Limited', 'Textile'),
    ('Nishat Mills Limited', 'Textile'),
    ('Searle Pakistan Limited', 'Pharmaceuticals'),
    ('Indus Motor Company Limited', 'Automobile'),
    ('Millat Tractors Limited', 'Automobile'),
    ('Nestle Pakistan Limited', 'Food'),
    ('Colgate-Palmolive Pakistan Limited', 'Consumer Goods'),
    ('ICI Pakistan Limited', 'Chemicals'),
    ('Pakistan Telecommunication Company Limited', 'Telecom');

INSERT INTO instrument_listing (stock_id, exchange_id, listing_symbol, listing_date)
SELECT s.stock_id, e.exchange_id, v.listing_symbol, NULL
FROM (
    VALUES
        ('Habib Bank Limited', 'HBL'),
        ('Meezan Bank Limited', 'MEBL'),
        ('MCB Bank Limited', 'MCB'),
        ('United Bank Limited', 'UBL'),
        ('Bank Alfalah Limited', 'BAFL'),
        ('Oil and Gas Development Company Limited', 'OGDC'),
        ('Pakistan Petroleum Limited', 'PPL'),
        ('Pakistan State Oil Company Limited', 'PSO'),
        ('Mari Petroleum Company Limited', 'MARI'),
        ('Lucky Cement Limited', 'LUCK'),
        ('D. G. Khan Cement Company Limited', 'DGKC'),
        ('Maple Leaf Cement Factory Limited', 'MLCF'),
        ('Fauji Cement Company Limited', 'FCCL'),
        ('Fauji Fertilizer Company Limited', 'FFC'),
        ('Engro Fertilizers Limited', 'EFERT'),
        ('Engro Holdings Limited', 'ENGROH'),
        ('The Hub Power Company Limited', 'HUBC'),
        ('Kot Addu Power Company Limited', 'KAPCO'),
        ('Systems Limited', 'SYS'),
        ('TRG Pakistan Limited', 'TRG'),
        ('NetSol Technologies Limited', 'NETSOL'),
        ('Interloop Limited', 'ILP'),
        ('Nishat Mills Limited', 'NML'),
        ('Searle Pakistan Limited', 'SEARL'),
        ('Indus Motor Company Limited', 'INDU'),
        ('Millat Tractors Limited', 'MTL'),
        ('Nestle Pakistan Limited', 'NESTLE'),
        ('Colgate-Palmolive Pakistan Limited', 'COLG'),
        ('ICI Pakistan Limited', 'ICI'),
        ('Pakistan Telecommunication Company Limited', 'PTC')
) AS v(company_name, listing_symbol)
JOIN stock s ON s.company_name = v.company_name
CROSS JOIN exchange e
WHERE e.exchange_code = 'PSX'
ORDER BY s.stock_id;

-- Insert data-import batches (one per month of daily prices, plus two problem batches).
-- The record counts are filled in below, once the prices and the rejected rows exist.

INSERT INTO data_import (admin_user_id, file_name, imported_at, import_status)
SELECT u.user_id, v.file_name, v.imported_at::TIMESTAMPTZ, v.import_status
FROM (
    VALUES
        ('admin@example.com', 'synthetic_psx_2024_09.csv', '2024-09-28 18:00:00+05', 'COMPLETED'),
        ('admin@example.com', 'synthetic_psx_2024_10.csv', '2024-10-28 18:00:00+05', 'COMPLETED'),
        ('admin@example.com', 'synthetic_psx_2024_11.csv', '2024-11-28 18:00:00+05', 'COMPLETED'),
        ('admin@example.com', 'synthetic_psx_2024_12.csv', '2024-12-28 18:00:00+05', 'COMPLETED'),
        ('admin@example.com', 'synthetic_psx_2025_01.csv', '2025-01-28 18:00:00+05', 'COMPLETED'),
        ('admin@example.com', 'synthetic_psx_2025_02.csv', '2025-02-28 18:00:00+05', 'COMPLETED'),
        ('admin@example.com', 'synthetic_psx_2025_03.csv', '2025-03-28 18:00:00+05', 'COMPLETED'),
        ('admin@example.com', 'synthetic_psx_2025_04.csv', '2025-04-28 18:00:00+05', 'COMPLETED'),
        ('admin@example.com', 'synthetic_psx_2025_05.csv', '2025-05-28 18:00:00+05', 'COMPLETED'),
        ('admin@example.com', 'synthetic_psx_2025_06.csv', '2025-06-28 18:00:00+05', 'COMPLETED'),
        ('hira@example.com', 'synthetic_psx_2025_07_corrupt.csv', '2025-07-02 10:15:00+05', 'FAILED'),
        ('bilal@example.com', 'synthetic_psx_2025_07_pending.csv', '2025-07-03 09:00:00+05', 'VALIDATING')
) AS v(email, file_name, imported_at, import_status)
JOIN app_user u ON u.email = v.email;

-- Generate synthetic daily prices (2024-09-02 to 2025-06-30). Deterministic: the random
-- generator is seeded, so every run produces the same prices.
-- Each stock follows a random walk whose drift changes direction every 30 to 60 trading days.

DO $$
DECLARE
    v_listing   RECORD;
    v_day       DATE;
    v_price     NUMERIC;
    v_open      NUMERIC;
    v_close     NUMERIC;
    v_high      NUMERIC;
    v_low       NUMERIC;
    v_drift     NUMERIC;
    v_sigma     NUMERIC;
    v_regime    INTEGER;
    v_base_vol  NUMERIC;
    v_ret       NUMERIC;
    v_import    BIGINT;
    v_n         INTEGER;
BEGIN
    PERFORM setseed(0.2025);
    FOR v_listing IN SELECT listing_id FROM instrument_listing ORDER BY listing_id LOOP
        v_price    := 40 + ((v_listing.listing_id * 37) % 460);
        v_sigma    := 0.011 + (v_listing.listing_id % 5) * 0.003;
        v_base_vol := 200000 + (v_listing.listing_id * 53000) % 900000;
        v_drift    := 0.0012;
        v_regime   := 30 + (random()::NUMERIC * 30)::INTEGER;
        v_n        := 0;
        FOR v_day IN
            SELECT d::DATE
            FROM generate_series(DATE '2024-09-02', DATE '2025-06-30', INTERVAL '1 day') AS d
            WHERE EXTRACT(ISODOW FROM d) BETWEEN 1 AND 5
              -- illustrative public holidays, not a full PSX calendar
              AND d::DATE NOT IN (DATE '2024-12-25', DATE '2025-01-01', DATE '2025-02-05',
                                  DATE '2025-03-31', DATE '2025-04-01', DATE '2025-05-01')
            ORDER BY d
        LOOP
            v_n := v_n + 1;
            IF v_n % v_regime = 0 THEN
                v_drift  := -v_drift + (random()::NUMERIC - 0.5) * 0.0008;
                v_regime := 30 + (random()::NUMERIC * 30)::INTEGER;
            END IF;
            v_open  := ROUND(v_price * (1 + (random()::NUMERIC - 0.5) * 0.006), 2);
            v_ret   := v_drift + v_sigma * ((random()::NUMERIC + random()::NUMERIC + random()::NUMERIC + random()::NUMERIC - 2) * 1.7);
            v_close := GREATEST(ROUND(v_open * (1 + v_ret), 2), 1);
            v_high  := ROUND(GREATEST(v_open, v_close) * (1 + random()::NUMERIC * 0.008), 2);
            v_low   := ROUND(LEAST(v_open, v_close) * (1 - random()::NUMERIC * 0.008), 2);
            SELECT import_id INTO v_import
            FROM data_import
            WHERE file_name = 'synthetic_psx_' || to_char(v_day, 'YYYY_MM') || '.csv';
            INSERT INTO market_data (listing_id, import_id, trading_date, open_price, high_price, low_price, close_price, volume)
            VALUES (v_listing.listing_id, v_import, v_day, v_open, v_high, v_low, v_close,
                    (v_base_vol * (0.6 + random()::NUMERIC * 0.8) * (1 + LEAST(ABS(v_ret) * 25, 1.5)))::BIGINT);
            v_price := v_close;
        END LOOP;
    END LOOP;
END $$;

-- Rejected rows of the imports (3 monthly batches had a few bad rows, the corrupt batch failed entirely)

INSERT INTO import_error (import_id, row_number, column_name, error_description)
SELECT di.import_id, gs.row_number,
       CASE gs.row_number % 3 WHEN 0 THEN 'close_price' WHEN 1 THEN 'volume' ELSE 'high_price' END,
       CASE gs.row_number % 3 WHEN 0 THEN 'Invalid closing price value'
                              WHEN 1 THEN 'Invalid trading volume value'
                              ELSE 'Invalid high price value' END
FROM data_import di
JOIN (VALUES ('synthetic_psx_2024_11.csv', 6), ('synthetic_psx_2025_02.csv', 4),
             ('synthetic_psx_2025_04.csv', 3), ('synthetic_psx_2025_07_corrupt.csv', 3)) AS bad(file_name, n)
  ON bad.file_name = di.file_name
CROSS JOIN LATERAL generate_series(2, 1 + bad.n) AS gs(row_number);

-- Record counts of every import: accepted = prices loaded, rejected = rejected rows

UPDATE data_import di
SET accepted_records = c.accepted,
    rejected_records = c.rejected,
    total_records    = c.accepted + c.rejected,
    import_status    = CASE WHEN di.import_status = 'COMPLETED' AND c.rejected > 0
                            THEN 'PARTIAL' ELSE di.import_status END
FROM (
    SELECT d.import_id,
           (SELECT COUNT(*) FROM market_data m WHERE m.import_id = d.import_id) AS accepted,
           (SELECT COUNT(*) FROM import_error e WHERE e.import_id = d.import_id) AS rejected
    FROM data_import d
) c
WHERE c.import_id = di.import_id;

-- Insert trading strategies

INSERT INTO trading_strategy (user_id, strategy_name, description, strategy_type, strategy_status)
SELECT u.user_id, v.strategy_name, v.description, v.strategy_type, v.strategy_status
FROM (
    VALUES
        ('ali@example.com', 'Moving Average Crossover', 'Enters when the short-term moving average crosses above the long-term moving average.', 'MA_CROSSOVER', 'ACTIVE'),
        ('ahmed@example.com', 'RSI Reversal', 'Enters when RSI falls below the oversold threshold.', 'RSI_REVERSAL', 'ACTIVE'),
        ('sara@example.com', 'Momentum Breakout', 'Enters when the close breaks above the recent high on above-average volume.', 'MOMENTUM_BREAKOUT', 'ACTIVE'),
        ('usman@example.com', 'Mean Reversion', 'Enters when the price falls well below its moving average.', 'MEAN_REVERSION', 'ACTIVE'),
        ('hira@example.com', 'Trend Following', 'Enters when the price crosses above the trend average.', 'TREND_FOLLOWING', 'ACTIVE'),
        ('bilal@example.com', 'Moving Average Crossover', 'Enters when the short-term moving average crosses above the long-term moving average.', 'MA_CROSSOVER', 'ACTIVE'),
        ('ayesha@example.com', 'RSI Reversal', 'Enters when RSI falls below the oversold threshold.', 'RSI_REVERSAL', 'ACTIVE'),
        ('zain@example.com', 'Momentum Breakout', 'Enters when the close breaks above the recent high on above-average volume.', 'MOMENTUM_BREAKOUT', 'ACTIVE'),
        ('fatima@example.com', 'Mean Reversion', 'Enters when the price falls well below its moving average.', 'MEAN_REVERSION', 'ACTIVE'),
        ('hamza@example.com', 'Trend Following', 'Enters when the price crosses above the trend average.', 'TREND_FOLLOWING', 'ACTIVE'),
        ('mariam@example.com', 'Moving Average Crossover', 'Enters when the short-term moving average crosses above the long-term moving average.', 'MA_CROSSOVER', 'ACTIVE'),
        ('omar@example.com', 'RSI Reversal', 'Enters when RSI falls below the oversold threshold.', 'RSI_REVERSAL', 'ACTIVE'),
        ('noor@example.com', 'Momentum Breakout', 'Enters when the close breaks above the recent high on above-average volume.', 'MOMENTUM_BREAKOUT', 'ACTIVE'),
        ('taha@example.com', 'Mean Reversion', 'Enters when the price falls well below its moving average.', 'MEAN_REVERSION', 'ACTIVE'),
        ('iqra@example.com', 'Trend Following', 'Enters when the price crosses above the trend average.', 'TREND_FOLLOWING', 'ACTIVE'),
        ('saad@example.com', 'Moving Average Crossover', 'Enters when the short-term moving average crosses above the long-term moving average.', 'MA_CROSSOVER', 'ACTIVE'),
        ('rabia@example.com', 'RSI Reversal', 'Enters when RSI falls below the oversold threshold.', 'RSI_REVERSAL', 'ACTIVE'),
        ('danish@example.com', 'Momentum Breakout', 'Enters when the close breaks above the recent high on above-average volume.', 'MOMENTUM_BREAKOUT', 'ACTIVE'),
        ('hina@example.com', 'Mean Reversion', 'Enters when the price falls well below its moving average.', 'MEAN_REVERSION', 'ACTIVE'),
        ('faisal@example.com', 'Trend Following', 'Enters when the price crosses above the trend average.', 'TREND_FOLLOWING', 'ACTIVE'),
        ('maham@example.com', 'Moving Average Crossover', 'Enters when the short-term moving average crosses above the long-term moving average.', 'MA_CROSSOVER', 'ACTIVE'),
        ('junaid@example.com', 'RSI Reversal', 'Enters when RSI falls below the oversold threshold.', 'RSI_REVERSAL', 'ACTIVE'),
        ('sana@example.com', 'Momentum Breakout', 'Enters when the close breaks above the recent high on above-average volume.', 'MOMENTUM_BREAKOUT', 'ACTIVE'),
        ('kamran@example.com', 'Mean Reversion', 'Enters when the price falls well below its moving average.', 'MEAN_REVERSION', 'ACTIVE'),
        ('laiba@example.com', 'Trend Following', 'Enters when the price crosses above the trend average.', 'TREND_FOLLOWING', 'ACTIVE'),
        ('adeel@example.com', 'Moving Average Crossover', 'Enters when the short-term moving average crosses above the long-term moving average.', 'MA_CROSSOVER', 'ACTIVE'),
        ('mehwish@example.com', 'RSI Reversal', 'Enters when RSI falls below the oversold threshold.', 'RSI_REVERSAL', 'ACTIVE'),
        ('shahzaib@example.com', 'Momentum Breakout', 'Enters when the close breaks above the recent high on above-average volume.', 'MOMENTUM_BREAKOUT', 'ACTIVE'),
        ('amna@example.com', 'Mean Reversion', 'Enters when the price falls well below its moving average.', 'MEAN_REVERSION', 'ACTIVE'),
        ('ali@example.com', 'RSI Reversal', 'Enters when RSI falls below the oversold threshold.', 'RSI_REVERSAL', 'ACTIVE'),
        ('hira@example.com', 'Golden Cross Trend', 'Enters when the short-term moving average crosses above the long-term moving average.', 'MA_CROSSOVER', 'ACTIVE'),
        ('sara@example.com', 'Trend Rider', 'Enters when the price crosses above the trend average.', 'TREND_FOLLOWING', 'ACTIVE'),
        ('zain@example.com', 'RSI Swing', 'Enters when RSI falls below the oversold threshold.', 'RSI_REVERSAL', 'ARCHIVED'),
        ('omar@example.com', 'Range Breakout', 'Enters when the close breaks above the recent high on above-average volume.', 'MOMENTUM_BREAKOUT', 'ACTIVE'),
        ('iqra@example.com', 'Bollinger Pullback', 'Enters when the price falls well below its moving average.', 'MEAN_REVERSION', 'ARCHIVED')
) AS v(email, strategy_name, description, strategy_type, strategy_status)
JOIN app_user u ON u.email = v.email
ORDER BY u.user_id, v.strategy_name;

-- Strategy versions. Each later version is derived from the previous one (parent_version_id).

CREATE TEMP TABLE seed_version_source (email TEXT, strategy_name TEXT, version_number INTEGER, trading_logic TEXT);
INSERT INTO seed_version_source VALUES
        ('ali@example.com', 'Moving Average Crossover', 1, 'Buy when the short-term moving average crosses above the long-term moving average; sell when it crosses below. Initial version.'),
        ('ahmed@example.com', 'RSI Reversal', 1, 'Buy when RSI falls below the oversold threshold; sell when RSI rises above the overbought threshold. Initial version.'),
        ('ahmed@example.com', 'RSI Reversal', 2, 'Buy when RSI falls below the oversold threshold; sell when RSI rises above the overbought threshold. Longer observation windows to reduce false signals.'),
        ('sara@example.com', 'Momentum Breakout', 1, 'Buy when the close breaks above the recent high on above-average volume; sell when it falls below the recent low. Initial version.'),
        ('sara@example.com', 'Momentum Breakout', 2, 'Buy when the close breaks above the recent high on above-average volume; sell when it falls below the recent low. Longer observation windows to reduce false signals.'),
        ('sara@example.com', 'Momentum Breakout', 3, 'Buy when the close breaks above the recent high on above-average volume; sell when it falls below the recent low. Tuned thresholds after reviewing the previous results.'),
        ('usman@example.com', 'Mean Reversion', 1, 'Buy when the price falls well below its moving average; sell when it returns to the average. Initial version.'),
        ('hira@example.com', 'Trend Following', 1, 'Buy when the price crosses above the trend average; sell when it falls below the shorter exit average. Initial version.'),
        ('hira@example.com', 'Trend Following', 2, 'Buy when the price crosses above the trend average; sell when it falls below the shorter exit average. Longer observation windows to reduce false signals.'),
        ('bilal@example.com', 'Moving Average Crossover', 1, 'Buy when the short-term moving average crosses above the long-term moving average; sell when it crosses below. Initial version.'),
        ('bilal@example.com', 'Moving Average Crossover', 2, 'Buy when the short-term moving average crosses above the long-term moving average; sell when it crosses below. Longer observation windows to reduce false signals.'),
        ('bilal@example.com', 'Moving Average Crossover', 3, 'Buy when the short-term moving average crosses above the long-term moving average; sell when it crosses below. Tuned thresholds after reviewing the previous results.'),
        ('ayesha@example.com', 'RSI Reversal', 1, 'Buy when RSI falls below the oversold threshold; sell when RSI rises above the overbought threshold. Initial version.'),
        ('zain@example.com', 'Momentum Breakout', 1, 'Buy when the close breaks above the recent high on above-average volume; sell when it falls below the recent low. Initial version.'),
        ('zain@example.com', 'Momentum Breakout', 2, 'Buy when the close breaks above the recent high on above-average volume; sell when it falls below the recent low. Longer observation windows to reduce false signals.'),
        ('fatima@example.com', 'Mean Reversion', 1, 'Buy when the price falls well below its moving average; sell when it returns to the average. Initial version.'),
        ('fatima@example.com', 'Mean Reversion', 2, 'Buy when the price falls well below its moving average; sell when it returns to the average. Longer observation windows to reduce false signals.'),
        ('fatima@example.com', 'Mean Reversion', 3, 'Buy when the price falls well below its moving average; sell when it returns to the average. Tuned thresholds after reviewing the previous results.'),
        ('hamza@example.com', 'Trend Following', 1, 'Buy when the price crosses above the trend average; sell when it falls below the shorter exit average. Initial version.'),
        ('mariam@example.com', 'Moving Average Crossover', 1, 'Buy when the short-term moving average crosses above the long-term moving average; sell when it crosses below. Initial version.'),
        ('mariam@example.com', 'Moving Average Crossover', 2, 'Buy when the short-term moving average crosses above the long-term moving average; sell when it crosses below. Longer observation windows to reduce false signals.'),
        ('omar@example.com', 'RSI Reversal', 1, 'Buy when RSI falls below the oversold threshold; sell when RSI rises above the overbought threshold. Initial version.'),
        ('omar@example.com', 'RSI Reversal', 2, 'Buy when RSI falls below the oversold threshold; sell when RSI rises above the overbought threshold. Longer observation windows to reduce false signals.'),
        ('omar@example.com', 'RSI Reversal', 3, 'Buy when RSI falls below the oversold threshold; sell when RSI rises above the overbought threshold. Tuned thresholds after reviewing the previous results.'),
        ('noor@example.com', 'Momentum Breakout', 1, 'Buy when the close breaks above the recent high on above-average volume; sell when it falls below the recent low. Initial version.'),
        ('taha@example.com', 'Mean Reversion', 1, 'Buy when the price falls well below its moving average; sell when it returns to the average. Initial version.'),
        ('taha@example.com', 'Mean Reversion', 2, 'Buy when the price falls well below its moving average; sell when it returns to the average. Longer observation windows to reduce false signals.'),
        ('iqra@example.com', 'Trend Following', 1, 'Buy when the price crosses above the trend average; sell when it falls below the shorter exit average. Initial version.'),
        ('iqra@example.com', 'Trend Following', 2, 'Buy when the price crosses above the trend average; sell when it falls below the shorter exit average. Longer observation windows to reduce false signals.'),
        ('iqra@example.com', 'Trend Following', 3, 'Buy when the price crosses above the trend average; sell when it falls below the shorter exit average. Tuned thresholds after reviewing the previous results.'),
        ('saad@example.com', 'Moving Average Crossover', 1, 'Buy when the short-term moving average crosses above the long-term moving average; sell when it crosses below. Initial version.'),
        ('rabia@example.com', 'RSI Reversal', 1, 'Buy when RSI falls below the oversold threshold; sell when RSI rises above the overbought threshold. Initial version.'),
        ('rabia@example.com', 'RSI Reversal', 2, 'Buy when RSI falls below the oversold threshold; sell when RSI rises above the overbought threshold. Longer observation windows to reduce false signals.'),
        ('danish@example.com', 'Momentum Breakout', 1, 'Buy when the close breaks above the recent high on above-average volume; sell when it falls below the recent low. Initial version.'),
        ('danish@example.com', 'Momentum Breakout', 2, 'Buy when the close breaks above the recent high on above-average volume; sell when it falls below the recent low. Longer observation windows to reduce false signals.'),
        ('danish@example.com', 'Momentum Breakout', 3, 'Buy when the close breaks above the recent high on above-average volume; sell when it falls below the recent low. Tuned thresholds after reviewing the previous results.'),
        ('hina@example.com', 'Mean Reversion', 1, 'Buy when the price falls well below its moving average; sell when it returns to the average. Initial version.'),
        ('faisal@example.com', 'Trend Following', 1, 'Buy when the price crosses above the trend average; sell when it falls below the shorter exit average. Initial version.'),
        ('faisal@example.com', 'Trend Following', 2, 'Buy when the price crosses above the trend average; sell when it falls below the shorter exit average. Longer observation windows to reduce false signals.'),
        ('maham@example.com', 'Moving Average Crossover', 1, 'Buy when the short-term moving average crosses above the long-term moving average; sell when it crosses below. Initial version.'),
        ('maham@example.com', 'Moving Average Crossover', 2, 'Buy when the short-term moving average crosses above the long-term moving average; sell when it crosses below. Longer observation windows to reduce false signals.'),
        ('maham@example.com', 'Moving Average Crossover', 3, 'Buy when the short-term moving average crosses above the long-term moving average; sell when it crosses below. Tuned thresholds after reviewing the previous results.'),
        ('junaid@example.com', 'RSI Reversal', 1, 'Buy when RSI falls below the oversold threshold; sell when RSI rises above the overbought threshold. Initial version.'),
        ('sana@example.com', 'Momentum Breakout', 1, 'Buy when the close breaks above the recent high on above-average volume; sell when it falls below the recent low. Initial version.'),
        ('sana@example.com', 'Momentum Breakout', 2, 'Buy when the close breaks above the recent high on above-average volume; sell when it falls below the recent low. Longer observation windows to reduce false signals.'),
        ('kamran@example.com', 'Mean Reversion', 1, 'Buy when the price falls well below its moving average; sell when it returns to the average. Initial version.'),
        ('kamran@example.com', 'Mean Reversion', 2, 'Buy when the price falls well below its moving average; sell when it returns to the average. Longer observation windows to reduce false signals.'),
        ('kamran@example.com', 'Mean Reversion', 3, 'Buy when the price falls well below its moving average; sell when it returns to the average. Tuned thresholds after reviewing the previous results.'),
        ('laiba@example.com', 'Trend Following', 1, 'Buy when the price crosses above the trend average; sell when it falls below the shorter exit average. Initial version.'),
        ('adeel@example.com', 'Moving Average Crossover', 1, 'Buy when the short-term moving average crosses above the long-term moving average; sell when it crosses below. Initial version.'),
        ('adeel@example.com', 'Moving Average Crossover', 2, 'Buy when the short-term moving average crosses above the long-term moving average; sell when it crosses below. Longer observation windows to reduce false signals.'),
        ('mehwish@example.com', 'RSI Reversal', 1, 'Buy when RSI falls below the oversold threshold; sell when RSI rises above the overbought threshold. Initial version.'),
        ('mehwish@example.com', 'RSI Reversal', 2, 'Buy when RSI falls below the oversold threshold; sell when RSI rises above the overbought threshold. Longer observation windows to reduce false signals.'),
        ('mehwish@example.com', 'RSI Reversal', 3, 'Buy when RSI falls below the oversold threshold; sell when RSI rises above the overbought threshold. Tuned thresholds after reviewing the previous results.'),
        ('shahzaib@example.com', 'Momentum Breakout', 1, 'Buy when the close breaks above the recent high on above-average volume; sell when it falls below the recent low. Initial version.'),
        ('amna@example.com', 'Mean Reversion', 1, 'Buy when the price falls well below its moving average; sell when it returns to the average. Initial version.'),
        ('amna@example.com', 'Mean Reversion', 2, 'Buy when the price falls well below its moving average; sell when it returns to the average. Longer observation windows to reduce false signals.'),
        ('ali@example.com', 'RSI Reversal', 1, 'Buy when RSI falls below the oversold threshold; sell when RSI rises above the overbought threshold. Initial version.'),
        ('ali@example.com', 'RSI Reversal', 2, 'Buy when RSI falls below the oversold threshold; sell when RSI rises above the overbought threshold. Longer observation windows to reduce false signals.'),
        ('ali@example.com', 'RSI Reversal', 3, 'Buy when RSI falls below the oversold threshold; sell when RSI rises above the overbought threshold. Tuned thresholds after reviewing the previous results.'),
        ('hira@example.com', 'Golden Cross Trend', 1, 'Buy when the short-term moving average crosses above the long-term moving average; sell when it crosses below. Initial version.'),
        ('sara@example.com', 'Trend Rider', 1, 'Buy when the price crosses above the trend average; sell when it falls below the shorter exit average. Initial version.'),
        ('sara@example.com', 'Trend Rider', 2, 'Buy when the price crosses above the trend average; sell when it falls below the shorter exit average. Longer observation windows to reduce false signals.'),
        ('zain@example.com', 'RSI Swing', 1, 'Buy when RSI falls below the oversold threshold; sell when RSI rises above the overbought threshold. Initial version.'),
        ('zain@example.com', 'RSI Swing', 2, 'Buy when RSI falls below the oversold threshold; sell when RSI rises above the overbought threshold. Longer observation windows to reduce false signals.'),
        ('zain@example.com', 'RSI Swing', 3, 'Buy when RSI falls below the oversold threshold; sell when RSI rises above the overbought threshold. Tuned thresholds after reviewing the previous results.'),
        ('omar@example.com', 'Range Breakout', 1, 'Buy when the close breaks above the recent high on above-average volume; sell when it falls below the recent low. Initial version.'),
        ('iqra@example.com', 'Bollinger Pullback', 1, 'Buy when the price falls well below its moving average; sell when it returns to the average. Initial version.'),
        ('iqra@example.com', 'Bollinger Pullback', 2, 'Buy when the price falls well below its moving average; sell when it returns to the average. Longer observation windows to reduce false signals.');

DO $$
BEGIN
    FOR n IN 1..3 LOOP
        INSERT INTO strategy_version (strategy_id, version_number, parent_version_id, trading_logic)
        SELECT ts.strategy_id, s.version_number, p.version_id, s.trading_logic
        FROM seed_version_source s
        JOIN app_user u ON u.email = s.email
        JOIN trading_strategy ts ON ts.user_id = u.user_id AND ts.strategy_name = s.strategy_name
        LEFT JOIN strategy_version p
               ON p.strategy_id = ts.strategy_id AND p.version_number = s.version_number - 1
        WHERE s.version_number = n
        ORDER BY ts.strategy_id;
    END LOOP;
END $$;

-- Parameters of every version (one row per parameter)

INSERT INTO strategy_parameter (version_id, parameter_name, parameter_value)
SELECT sv.version_id, v.parameter_name, v.parameter_value
FROM (
    VALUES
        ('ali@example.com', 'Moving Average Crossover', 1, 'short_window', 5),
        ('ali@example.com', 'Moving Average Crossover', 1, 'long_window', 15),
        ('ahmed@example.com', 'RSI Reversal', 1, 'rsi_period', 10),
        ('ahmed@example.com', 'RSI Reversal', 1, 'oversold', 25),
        ('ahmed@example.com', 'RSI Reversal', 1, 'overbought', 80),
        ('ahmed@example.com', 'RSI Reversal', 2, 'rsi_period', 14),
        ('ahmed@example.com', 'RSI Reversal', 2, 'oversold', 30),
        ('ahmed@example.com', 'RSI Reversal', 2, 'overbought', 65),
        ('sara@example.com', 'Momentum Breakout', 1, 'lookback_period', 20),
        ('sara@example.com', 'Momentum Breakout', 1, 'volume_multiplier', 1.2),
        ('sara@example.com', 'Momentum Breakout', 2, 'lookback_period', 25),
        ('sara@example.com', 'Momentum Breakout', 2, 'volume_multiplier', 1.3),
        ('sara@example.com', 'Momentum Breakout', 3, 'lookback_period', 30),
        ('sara@example.com', 'Momentum Breakout', 3, 'volume_multiplier', 1.0),
        ('usman@example.com', 'Mean Reversion', 1, 'lookback_period', 25),
        ('usman@example.com', 'Mean Reversion', 1, 'deviation_threshold', 2.0),
        ('hira@example.com', 'Trend Following', 1, 'trend_period', 40),
        ('hira@example.com', 'Trend Following', 1, 'exit_period', 9),
        ('hira@example.com', 'Trend Following', 2, 'trend_period', 20),
        ('hira@example.com', 'Trend Following', 2, 'exit_period', 11),
        ('bilal@example.com', 'Moving Average Crossover', 1, 'short_window', 5),
        ('bilal@example.com', 'Moving Average Crossover', 1, 'long_window', 20),
        ('bilal@example.com', 'Moving Average Crossover', 2, 'short_window', 8),
        ('bilal@example.com', 'Moving Average Crossover', 2, 'long_window', 37),
        ('bilal@example.com', 'Moving Average Crossover', 3, 'short_window', 10),
        ('bilal@example.com', 'Moving Average Crossover', 3, 'long_window', 50),
        ('ayesha@example.com', 'RSI Reversal', 1, 'rsi_period', 10),
        ('ayesha@example.com', 'RSI Reversal', 1, 'oversold', 30),
        ('ayesha@example.com', 'RSI Reversal', 1, 'overbought', 75),
        ('zain@example.com', 'Momentum Breakout', 1, 'lookback_period', 20),
        ('zain@example.com', 'Momentum Breakout', 1, 'volume_multiplier', 1.3),
        ('zain@example.com', 'Momentum Breakout', 2, 'lookback_period', 25),
        ('zain@example.com', 'Momentum Breakout', 2, 'volume_multiplier', 1.0),
        ('fatima@example.com', 'Mean Reversion', 1, 'lookback_period', 10),
        ('fatima@example.com', 'Mean Reversion', 1, 'deviation_threshold', 1.2),
        ('fatima@example.com', 'Mean Reversion', 2, 'lookback_period', 15),
        ('fatima@example.com', 'Mean Reversion', 2, 'deviation_threshold', 1.8),
        ('fatima@example.com', 'Mean Reversion', 3, 'lookback_period', 20),
        ('fatima@example.com', 'Mean Reversion', 3, 'deviation_threshold', 1.2),
        ('hamza@example.com', 'Trend Following', 1, 'trend_period', 40),
        ('hamza@example.com', 'Trend Following', 1, 'exit_period', 5),
        ('mariam@example.com', 'Moving Average Crossover', 1, 'short_window', 5),
        ('mariam@example.com', 'Moving Average Crossover', 1, 'long_window', 15),
        ('mariam@example.com', 'Moving Average Crossover', 2, 'short_window', 8),
        ('mariam@example.com', 'Moving Average Crossover', 2, 'long_window', 29),
        ('omar@example.com', 'RSI Reversal', 1, 'rsi_period', 10),
        ('omar@example.com', 'RSI Reversal', 1, 'oversold', 35),
        ('omar@example.com', 'RSI Reversal', 1, 'overbought', 70),
        ('omar@example.com', 'RSI Reversal', 2, 'rsi_period', 14),
        ('omar@example.com', 'RSI Reversal', 2, 'oversold', 20),
        ('omar@example.com', 'RSI Reversal', 2, 'overbought', 75),
        ('omar@example.com', 'RSI Reversal', 3, 'rsi_period', 14),
        ('omar@example.com', 'RSI Reversal', 3, 'oversold', 25),
        ('omar@example.com', 'RSI Reversal', 3, 'overbought', 80),
        ('noor@example.com', 'Momentum Breakout', 1, 'lookback_period', 20),
        ('noor@example.com', 'Momentum Breakout', 1, 'volume_multiplier', 1.0),
        ('taha@example.com', 'Mean Reversion', 1, 'lookback_period', 15),
        ('taha@example.com', 'Mean Reversion', 1, 'deviation_threshold', 1.5),
        ('taha@example.com', 'Mean Reversion', 2, 'lookback_period', 20),
        ('taha@example.com', 'Mean Reversion', 2, 'deviation_threshold', 2.0),
        ('iqra@example.com', 'Trend Following', 1, 'trend_period', 40),
        ('iqra@example.com', 'Trend Following', 1, 'exit_period', 13),
        ('iqra@example.com', 'Trend Following', 2, 'trend_period', 20),
        ('iqra@example.com', 'Trend Following', 2, 'exit_period', 15),
        ('iqra@example.com', 'Trend Following', 3, 'trend_period', 25),
        ('iqra@example.com', 'Trend Following', 3, 'exit_period', 5),
        ('saad@example.com', 'Moving Average Crossover', 1, 'short_window', 5),
        ('saad@example.com', 'Moving Average Crossover', 1, 'long_window', 20),
        ('rabia@example.com', 'RSI Reversal', 1, 'rsi_period', 10),
        ('rabia@example.com', 'RSI Reversal', 1, 'oversold', 20),
        ('rabia@example.com', 'RSI Reversal', 1, 'overbought', 65),
        ('rabia@example.com', 'RSI Reversal', 2, 'rsi_period', 14),
        ('rabia@example.com', 'RSI Reversal', 2, 'oversold', 25),
        ('rabia@example.com', 'RSI Reversal', 2, 'overbought', 70),
        ('danish@example.com', 'Momentum Breakout', 1, 'lookback_period', 20),
        ('danish@example.com', 'Momentum Breakout', 1, 'volume_multiplier', 1.1),
        ('danish@example.com', 'Momentum Breakout', 2, 'lookback_period', 25),
        ('danish@example.com', 'Momentum Breakout', 2, 'volume_multiplier', 1.2),
        ('danish@example.com', 'Momentum Breakout', 3, 'lookback_period', 30),
        ('danish@example.com', 'Momentum Breakout', 3, 'volume_multiplier', 1.3),
        ('hina@example.com', 'Mean Reversion', 1, 'lookback_period', 20),
        ('hina@example.com', 'Mean Reversion', 1, 'deviation_threshold', 1.8),
        ('faisal@example.com', 'Trend Following', 1, 'trend_period', 40),
        ('faisal@example.com', 'Trend Following', 1, 'exit_period', 9),
        ('faisal@example.com', 'Trend Following', 2, 'trend_period', 20),
        ('faisal@example.com', 'Trend Following', 2, 'exit_period', 11),
        ('maham@example.com', 'Moving Average Crossover', 1, 'short_window', 5),
        ('maham@example.com', 'Moving Average Crossover', 1, 'long_window', 15),
        ('maham@example.com', 'Moving Average Crossover', 2, 'short_window', 8),
        ('maham@example.com', 'Moving Average Crossover', 2, 'long_window', 29),
        ('maham@example.com', 'Moving Average Crossover', 3, 'short_window', 10),
        ('maham@example.com', 'Moving Average Crossover', 3, 'long_window', 40),
        ('junaid@example.com', 'RSI Reversal', 1, 'rsi_period', 10),
        ('junaid@example.com', 'RSI Reversal', 1, 'oversold', 25),
        ('junaid@example.com', 'RSI Reversal', 1, 'overbought', 80),
        ('sana@example.com', 'Momentum Breakout', 1, 'lookback_period', 20),
        ('sana@example.com', 'Momentum Breakout', 1, 'volume_multiplier', 1.2),
        ('sana@example.com', 'Momentum Breakout', 2, 'lookback_period', 25),
        ('sana@example.com', 'Momentum Breakout', 2, 'volume_multiplier', 1.3),
        ('kamran@example.com', 'Mean Reversion', 1, 'lookback_period', 25),
        ('kamran@example.com', 'Mean Reversion', 1, 'deviation_threshold', 2.0),
        ('kamran@example.com', 'Mean Reversion', 2, 'lookback_period', 10),
        ('kamran@example.com', 'Mean Reversion', 2, 'deviation_threshold', 1.5),
        ('kamran@example.com', 'Mean Reversion', 3, 'lookback_period', 15),
        ('kamran@example.com', 'Mean Reversion', 3, 'deviation_threshold', 2.0),
        ('laiba@example.com', 'Trend Following', 1, 'trend_period', 40),
        ('laiba@example.com', 'Trend Following', 1, 'exit_period', 5),
        ('adeel@example.com', 'Moving Average Crossover', 1, 'short_window', 5),
        ('adeel@example.com', 'Moving Average Crossover', 1, 'long_window', 20),
        ('adeel@example.com', 'Moving Average Crossover', 2, 'short_window', 8),
        ('adeel@example.com', 'Moving Average Crossover', 2, 'long_window', 37),
        ('mehwish@example.com', 'RSI Reversal', 1, 'rsi_period', 10),
        ('mehwish@example.com', 'RSI Reversal', 1, 'oversold', 30),
        ('mehwish@example.com', 'RSI Reversal', 1, 'overbought', 75),
        ('mehwish@example.com', 'RSI Reversal', 2, 'rsi_period', 14),
        ('mehwish@example.com', 'RSI Reversal', 2, 'oversold', 35),
        ('mehwish@example.com', 'RSI Reversal', 2, 'overbought', 80),
        ('mehwish@example.com', 'RSI Reversal', 3, 'rsi_period', 14),
        ('mehwish@example.com', 'RSI Reversal', 3, 'oversold', 20),
        ('mehwish@example.com', 'RSI Reversal', 3, 'overbought', 65),
        ('shahzaib@example.com', 'Momentum Breakout', 1, 'lookback_period', 20),
        ('shahzaib@example.com', 'Momentum Breakout', 1, 'volume_multiplier', 1.3),
        ('amna@example.com', 'Mean Reversion', 1, 'lookback_period', 10),
        ('amna@example.com', 'Mean Reversion', 1, 'deviation_threshold', 1.2),
        ('amna@example.com', 'Mean Reversion', 2, 'lookback_period', 15),
        ('amna@example.com', 'Mean Reversion', 2, 'deviation_threshold', 1.8),
        ('ali@example.com', 'RSI Reversal', 1, 'rsi_period', 21),
        ('ali@example.com', 'RSI Reversal', 1, 'oversold', 25),
        ('ali@example.com', 'RSI Reversal', 1, 'overbought', 80),
        ('ali@example.com', 'RSI Reversal', 2, 'rsi_period', 7),
        ('ali@example.com', 'RSI Reversal', 2, 'oversold', 30),
        ('ali@example.com', 'RSI Reversal', 2, 'overbought', 65),
        ('ali@example.com', 'RSI Reversal', 3, 'rsi_period', 10),
        ('ali@example.com', 'RSI Reversal', 3, 'oversold', 35),
        ('ali@example.com', 'RSI Reversal', 3, 'overbought', 70),
        ('hira@example.com', 'Golden Cross Trend', 1, 'short_window', 5),
        ('hira@example.com', 'Golden Cross Trend', 1, 'long_window', 15),
        ('sara@example.com', 'Trend Rider', 1, 'trend_period', 25),
        ('sara@example.com', 'Trend Rider', 1, 'exit_period', 9),
        ('sara@example.com', 'Trend Rider', 2, 'trend_period', 30),
        ('sara@example.com', 'Trend Rider', 2, 'exit_period', 11),
        ('zain@example.com', 'RSI Swing', 1, 'rsi_period', 14),
        ('zain@example.com', 'RSI Swing', 1, 'oversold', 20),
        ('zain@example.com', 'RSI Swing', 1, 'overbought', 65),
        ('zain@example.com', 'RSI Swing', 2, 'rsi_period', 14),
        ('zain@example.com', 'RSI Swing', 2, 'oversold', 25),
        ('zain@example.com', 'RSI Swing', 2, 'overbought', 70),
        ('zain@example.com', 'RSI Swing', 3, 'rsi_period', 21),
        ('zain@example.com', 'RSI Swing', 3, 'oversold', 30),
        ('zain@example.com', 'RSI Swing', 3, 'overbought', 75),
        ('omar@example.com', 'Range Breakout', 1, 'lookback_period', 25),
        ('omar@example.com', 'Range Breakout', 1, 'volume_multiplier', 1.1),
        ('iqra@example.com', 'Bollinger Pullback', 1, 'lookback_period', 20),
        ('iqra@example.com', 'Bollinger Pullback', 1, 'deviation_threshold', 1.8),
        ('iqra@example.com', 'Bollinger Pullback', 2, 'lookback_period', 25),
        ('iqra@example.com', 'Bollinger Pullback', 2, 'deviation_threshold', 1.2)
) AS v(email, strategy_name, version_number, parameter_name, parameter_value)
JOIN app_user u ON u.email = v.email
JOIN trading_strategy ts ON ts.user_id = u.user_id AND ts.strategy_name = v.strategy_name
JOIN strategy_version sv ON sv.strategy_id = ts.strategy_id AND sv.version_number = v.version_number;

DROP TABLE seed_version_source;

COMMIT;

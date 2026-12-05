\set ON_ERROR_STOP on
BEGIN;
SET LOCAL datestyle TO 'ISO, YMD';

\copy users (user_id, email, full_name, phone, balance, created_at) FROM 'data/users.csv' WITH (FORMAT csv, HEADER MATCH, ENCODING 'UTF8')
\copy providers (provider_id, name, inn, contact_email, created_at) FROM 'data/providers.csv' WITH (FORMAT csv, HEADER MATCH, ENCODING 'UTF8')
\copy data_centers (dc_id, provider_id, name, country, city, address, tier) FROM 'data/data_centers.csv' WITH (FORMAT csv, HEADER MATCH, ENCODING 'UTF8')
\copy servers (server_id, dc_id, hostname, cpu_model, cpu_cores, ram_gb, storage_tb, status) FROM 'data/servers.csv' WITH (FORMAT csv, HEADER MATCH, ENCODING 'UTF8')
\copy gpu_models (gpu_model_id, vendor, name, vram_gb, fp16_tflops) FROM 'data/gpu_models.csv' WITH (FORMAT csv, HEADER MATCH, ENCODING 'UTF8')
\copy gpus (gpu_id, server_id, gpu_model_id, serial_number, slot_no) FROM 'data/gpus.csv' WITH (FORMAT csv, HEADER MATCH, ENCODING 'UTF8')
\copy tariffs (tariff_id, name, billing_unit, min_units, discount_pct, is_active) FROM 'data/tariffs.csv' WITH (FORMAT csv, HEADER MATCH, ENCODING 'UTF8')
\copy server_tariffs (server_id, tariff_id, price_per_unit) FROM 'data/server_tariffs.csv' WITH (FORMAT csv, HEADER MATCH, ENCODING 'UTF8')
\copy software_images (image_id, name, version, framework, cuda_version) FROM 'data/software_images.csv' WITH (FORMAT csv, HEADER MATCH, ENCODING 'UTF8')
\copy server_images (server_id, image_id, installed_at) FROM 'data/server_images.csv' WITH (FORMAT csv, HEADER MATCH, ENCODING 'UTF8')
\copy bookings (booking_id, user_id, server_id, tariff_id, period, status, total_price, created_at) FROM 'data/bookings.csv' WITH (FORMAT csv, HEADER MATCH, ENCODING 'UTF8')
\copy training_jobs (job_id, booking_id, image_id, name, params, status, started_at, finished_at) FROM 'data/training_jobs.csv' WITH (FORMAT csv, HEADER MATCH, ENCODING 'UTF8')
\copy payments (payment_id, booking_id, amount, method, status, paid_at) FROM 'data/payments.csv' WITH (FORMAT csv, HEADER MATCH, ENCODING 'UTF8')
\copy reviews (review_id, user_id, server_id, rating, comment, created_at) FROM 'data/reviews.csv' WITH (FORMAT csv, HEADER MATCH, ENCODING 'UTF8')

DO $$
DECLARE
    identity_column record;
    next_id bigint;
BEGIN
    FOR identity_column IN
        SELECT table_schema, table_name, column_name
        FROM information_schema.columns
        WHERE table_schema = current_schema()
          AND is_identity = 'YES'
          AND table_name IN (
              'users', 'providers', 'data_centers', 'servers', 'gpu_models', 'gpus',
              'tariffs', 'software_images', 'bookings', 'training_jobs', 'payments', 'reviews'
          )
    LOOP
        EXECUTE format(
            'SELECT COALESCE(max(%I), 0) + 1 FROM %I.%I',
            identity_column.column_name, identity_column.table_schema, identity_column.table_name
        ) INTO next_id;
        EXECUTE format(
            'ALTER TABLE %I.%I ALTER COLUMN %I RESTART WITH %s',
            identity_column.table_schema, identity_column.table_name, identity_column.column_name, next_id
        );
    END LOOP;
END $$;
COMMIT;

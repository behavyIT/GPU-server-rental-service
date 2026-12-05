WITH request AS (
    SELECT tstzrange('2026-12-01 12:00+00', '2026-12-01 18:00+00', '[)') AS period,
           6 AS hours, 40 AS min_vram_gb
)
SELECT s.hostname, d.city, offer.tariff_name, offer.estimated_price_rub
FROM servers AS s
JOIN data_centers AS d USING (dc_id)
CROSS JOIN request AS req
CROSS JOIN LATERAL (
    SELECT t.name AS tariff_name,
           round(st.price_per_unit * req.hours * (1 - t.discount_pct / 100), 2)
               AS estimated_price_rub
    FROM server_tariffs AS st
    JOIN tariffs AS t USING (tariff_id)
    WHERE st.server_id = s.server_id AND t.is_active
      AND t.billing_unit = 'hour' AND t.min_units <= req.hours
    ORDER BY estimated_price_rub, t.tariff_id
    LIMIT 1
) AS offer
WHERE s.status = 'active'
  AND EXISTS (
      SELECT 1 FROM gpus AS g JOIN gpu_models AS gm USING (gpu_model_id)
      WHERE g.server_id = s.server_id AND gm.vram_gb >= req.min_vram_gb
  )
  AND EXISTS (
      SELECT 1 FROM server_images AS si JOIN software_images AS i USING (image_id)
      WHERE si.server_id = s.server_id AND i.framework = 'pytorch'
        AND si.installed_at <= lower(req.period)
  )
  AND NOT EXISTS (
      SELECT 1 FROM bookings AS b
      WHERE b.server_id = s.server_id AND b.status <> 'cancelled'
        AND b.period && req.period
  )
ORDER BY offer.estimated_price_rub, s.hostname;

WITH effective_prices AS (
    SELECT s.server_id, s.hostname, t.tariff_id, t.name,
           t.billing_unit, t.min_units,
           round(st.price_per_unit * (1 - t.discount_pct / 100), 2) AS unit_price_rub
    FROM server_tariffs AS st
    JOIN servers AS s USING (server_id)
    JOIN tariffs AS t USING (tariff_id)
    WHERE s.status = 'active' AND t.is_active
), ranked_prices AS (
    SELECT ep.*,
           dense_rank() OVER (
               PARTITION BY server_id, billing_unit ORDER BY unit_price_rub
           ) AS price_rank
    FROM effective_prices AS ep
)
SELECT hostname, billing_unit, name AS tariff, min_units, unit_price_rub, price_rank
FROM ranked_prices
WHERE price_rank <= 2
ORDER BY hostname, billing_unit, price_rank, tariff_id;

WITH gpu_inventory AS (
    SELECT g.server_id, count(*) AS gpu_count, sum(gm.vram_gb) AS total_vram_gb
    FROM gpus AS g
    JOIN gpu_models AS gm USING (gpu_model_id)
    GROUP BY g.server_id
)
SELECT p.name AS provider, d.name AS data_center, d.city, d.tier,
       count(s.server_id) AS server_count,
       count(s.server_id) FILTER (WHERE s.status = 'active') AS active_servers,
       COALESCE(sum(gi.gpu_count) FILTER (WHERE s.status = 'active'), 0) AS active_gpus,
       COALESCE(sum(gi.total_vram_gb) FILTER (WHERE s.status = 'active'), 0) AS active_vram_gb
FROM providers AS p
JOIN data_centers AS d USING (provider_id)
LEFT JOIN servers AS s USING (dc_id)
LEFT JOIN gpu_inventory AS gi USING (server_id)
GROUP BY p.name, d.dc_id
ORDER BY active_vram_gb DESC, d.dc_id;

WITH monthly_receipts AS (
    SELECT d.provider_id, date_trunc('month', pay.paid_at AT TIME ZONE 'UTC') AS month,
           sum(pay.amount) AS receipts_rub
    FROM payments AS pay
    JOIN bookings AS b USING (booking_id)
    JOIN servers AS s USING (server_id)
    JOIN data_centers AS d USING (dc_id)
    WHERE pay.status = 'paid'
    GROUP BY d.provider_id, date_trunc('month', pay.paid_at AT TIME ZONE 'UTC')
), months AS (
    SELECT generate_series(min(month), max(month), interval '1 month') AS month
    FROM monthly_receipts
), monthly_series AS (
    SELECT p.provider_id, p.name, m.month, COALESCE(r.receipts_rub, 0) AS receipts_rub
    FROM (SELECT DISTINCT provider_id FROM monthly_receipts) AS activity
    JOIN providers AS p USING (provider_id)
    CROSS JOIN months AS m
    LEFT JOIN monthly_receipts AS r ON r.provider_id = p.provider_id AND r.month = m.month
), comparison AS (
    SELECT ms.*, lag(receipts_rub) OVER (PARTITION BY provider_id ORDER BY month) AS previous_rub
    FROM monthly_series AS ms
)
SELECT name AS provider, month::date, receipts_rub, previous_rub,
       round(100 * (receipts_rub - previous_rub) / NULLIF(previous_rub, 0), 2)
           AS change_pct
FROM comparison
ORDER BY provider, month;

WITH report_period AS (
    SELECT tstzrange('2026-11-01 00:00+00', '2026-12-01 00:00+00', '[)') AS period
), overlap_hours AS (
    SELECT b.server_id,
           sum(extract(epoch FROM upper(b.period * r.period) - lower(b.period * r.period))) / 3600
               AS booked_hours
    FROM bookings AS b
    CROSS JOIN report_period AS r
    WHERE b.status IN ('completed', 'active') AND b.period && r.period
    GROUP BY b.server_id
)
SELECT s.hostname, d.city, round(COALESCE(o.booked_hours, 0), 2) AS booked_hours,
       round(100 * COALESCE(o.booked_hours, 0) * 3600
             / extract(epoch FROM upper(r.period) - lower(r.period)), 2) AS utilization_pct
FROM servers AS s
JOIN data_centers AS d USING (dc_id)
CROSS JOIN report_period AS r
LEFT JOIN overlap_hours AS o USING (server_id)
ORDER BY utilization_pct DESC, s.hostname;

WITH purchase_history AS (
    SELECT u.user_id, u.email, b.booking_id, p.paid_at, p.amount,
           row_number() OVER purchase_order AS purchase_number,
           lag(p.paid_at) OVER purchase_order AS previous_paid_at,
           sum(p.amount) OVER (
               purchase_order ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
           ) AS cumulative_paid_rub
    FROM users AS u
    JOIN bookings AS b USING (user_id)
    JOIN payments AS p USING (booking_id)
    WHERE p.status = 'paid'
    WINDOW purchase_order AS (PARTITION BY u.user_id ORDER BY p.paid_at, b.booking_id)
)
SELECT email, booking_id, paid_at, purchase_number,
       round(extract(epoch FROM paid_at - previous_paid_at) / 86400, 1)
           AS days_since_previous_purchase,
       amount, cumulative_paid_rub
FROM purchase_history
WHERE purchase_number > 1
ORDER BY email, purchase_number;

SELECT b.booking_id, u.email, s.hostname, b.status AS booking_status,
       COALESCE(p.status, 'missing') AS payment_status,
       lower(b.period) AS rental_start, b.total_price
FROM bookings AS b
JOIN users AS u USING (user_id)
JOIN servers AS s USING (server_id)
LEFT JOIN payments AS p USING (booking_id)
WHERE b.status IN ('confirmed', 'active', 'completed')
  AND lower(b.period) <= TIMESTAMPTZ '2026-12-01 12:00+00'
  AND p.status IS DISTINCT FROM 'paid'
ORDER BY b.total_price DESC, b.booking_id;

SELECT method, count(*) AS recorded_payments,
       count(*) FILTER (WHERE status = 'pending') AS pending_payments,
       count(*) FILTER (WHERE status = 'failed') AS failed_payments,
       count(*) FILTER (WHERE status = 'refunded') AS refunded_payments,
       round(100.0 * count(*) FILTER (WHERE status = 'refunded')
             / NULLIF(count(*) FILTER (WHERE status IN ('paid', 'refunded')), 0), 2)
           AS refund_pct_of_successful_charges,
       COALESCE(sum(amount) FILTER (WHERE status = 'paid'), 0) AS retained_rub
FROM payments
GROUP BY method
ORDER BY retained_rub DESC, method;

WITH model_inventory AS (
    SELECT server_id, gpu_model_id, count(*) AS gpu_count
    FROM gpus
    GROUP BY server_id, gpu_model_id
), november AS (
    SELECT tstzrange('2026-11-01 00:00+00', '2026-12-01 00:00+00', '[)') AS period
), usage AS (
    SELECT mi.gpu_model_id, count(*) AS booking_count,
           sum(mi.gpu_count * extract(epoch FROM
               upper(b.period * n.period) - lower(b.period * n.period)
           )) / 3600 AS gpu_hours
    FROM november AS n
    JOIN bookings AS b ON b.period && n.period
    JOIN model_inventory AS mi USING (server_id)
    WHERE b.status = 'completed'
    GROUP BY mi.gpu_model_id
)
SELECT gm.vendor, gm.name, gm.vram_gb, u.booking_count, round(u.gpu_hours, 2) AS gpu_hours
FROM usage AS u
JOIN gpu_models AS gm USING (gpu_model_id)
ORDER BY u.gpu_hours DESC, gm.gpu_model_id
LIMIT 10;

WITH image_results AS (
    SELECT i.image_id, i.name, i.version, i.framework, count(*) AS finished_jobs,
           count(*) FILTER (WHERE j.status = 'succeeded') AS succeeded_jobs
    FROM training_jobs AS j
    JOIN software_images AS i USING (image_id)
    WHERE j.status IN ('succeeded', 'failed')
    GROUP BY i.image_id
), benchmarks AS (
    SELECT ir.*, 100.0 * succeeded_jobs / finished_jobs AS image_pct,
           100.0 * sum(succeeded_jobs) OVER framework_group
                 / sum(finished_jobs) OVER framework_group AS framework_pct
    FROM image_results AS ir
    WINDOW framework_group AS (PARTITION BY framework)
)
SELECT framework, name, version, finished_jobs,
       round(image_pct, 1) AS image_success_pct,
       round(framework_pct, 1) AS framework_success_pct,
       round(image_pct - framework_pct, 1) AS difference_pp
FROM benchmarks
WHERE finished_jobs >= 3
ORDER BY difference_pp, framework, name, version;

WITH durations AS (
    SELECT j.job_id, j.name, b.server_id, i.framework,
           extract(epoch FROM j.finished_at - j.started_at) / 60 AS duration_minutes
    FROM training_jobs AS j
    JOIN software_images AS i USING (image_id)
    JOIN bookings AS b USING (booking_id)
    WHERE j.status = 'succeeded' AND j.finished_at IS NOT NULL AND j.started_at IS NOT NULL
), thresholds AS (
    SELECT framework,
           percentile_cont(0.9) WITHIN GROUP (ORDER BY duration_minutes) AS p90_minutes
    FROM durations
    GROUP BY framework
    HAVING count(*) >= 5
)
SELECT d.job_id, d.name, s.hostname, d.framework,
       round(d.duration_minutes, 1) AS duration_minutes,
       round(t.p90_minutes::numeric, 1) AS framework_p90_minutes
FROM durations AS d
JOIN thresholds AS t USING (framework)
JOIN servers AS s USING (server_id)
WHERE d.duration_minutes >= t.p90_minutes
ORDER BY d.duration_minutes DESC, d.job_id;

WITH snapshot AS (
    SELECT TIMESTAMPTZ '2026-12-01 12:00+00' AS as_of
)
SELECT j.job_id, j.name, s.hostname, i.framework, j.params ->> 'epochs' AS planned_epochs,
       lower(b.period) AS rental_start, upper(b.period) AS rental_end,
       row_number() OVER (
           PARTITION BY b.server_id
           ORDER BY greatest(lower(b.period), snap.as_of), upper(b.period), j.job_id
       ) AS position_on_server
FROM training_jobs AS j
JOIN bookings AS b USING (booking_id)
JOIN servers AS s USING (server_id)
JOIN software_images AS i USING (image_id)
CROSS JOIN snapshot AS snap
WHERE j.status = 'queued' AND b.status IN ('active', 'confirmed')
  AND b.period && tstzrange(snap.as_of, snap.as_of + interval '336 hours', '[)')
ORDER BY greatest(lower(b.period), snap.as_of), rental_end, position_on_server, j.job_id;

WITH server_scores AS (
    SELECT s.server_id, s.hostname, d.country, d.city,
           count(*) AS review_count, avg(r.rating) AS average_rating
    FROM reviews AS r
    JOIN servers AS s USING (server_id)
    JOIN data_centers AS d USING (dc_id)
    WHERE s.status = 'active'
    GROUP BY s.server_id, d.country, d.city
    HAVING count(*) >= 3
), ranked_scores AS (
    SELECT ss.*, dense_rank() OVER (
        PARTITION BY country, city ORDER BY average_rating DESC, review_count DESC
    ) AS city_rank
    FROM server_scores AS ss
)
SELECT country, city, hostname, review_count, round(average_rating, 2) AS average_rating, city_rank
FROM ranked_scores
WHERE city_rank <= 3
ORDER BY country, city, city_rank, hostname;

WITH image_demand AS (
    SELECT i.image_id, i.name, i.version, i.framework, count(*) AS launched_jobs
    FROM training_jobs AS j
    JOIN software_images AS i USING (image_id)
    WHERE j.started_at IS NOT NULL
    GROUP BY i.image_id
), popular_images AS (
    SELECT id.*, row_number() OVER (
        PARTITION BY framework ORDER BY launched_jobs DESC, image_id
    ) AS popularity_rank
    FROM image_demand AS id
)
SELECT d.country, d.city, i.framework, i.name, i.version, i.launched_jobs,
       count(*) AS active_servers_without_image
FROM servers AS s
JOIN data_centers AS d USING (dc_id)
CROSS JOIN popular_images AS i
WHERE s.status = 'active' AND i.popularity_rank = 1
  AND NOT EXISTS (
      SELECT 1 FROM server_images AS si
      WHERE si.server_id = s.server_id AND si.image_id = i.image_id
  )
GROUP BY d.country, d.city, i.framework, i.name, i.version, i.launched_jobs
ORDER BY active_servers_without_image DESC, d.country, d.city, i.framework;

WITH available_offers AS (
    SELECT st.tariff_id, count(*) AS active_servers
    FROM server_tariffs AS st
    JOIN servers AS s USING (server_id)
    WHERE s.status = 'active'
    GROUP BY st.tariff_id
), tariff_demand AS (
    SELECT tariff_id, count(*) AS requests,
           count(*) FILTER (WHERE status = 'cancelled') AS cancellations,
           count(*) FILTER (WHERE status = 'completed') AS completed_bookings
    FROM bookings
    GROUP BY tariff_id
)
SELECT t.name AS tariff, t.billing_unit, o.active_servers,
       COALESCE(d.requests, 0) AS requests, COALESCE(d.completed_bookings, 0) AS completed_bookings,
       COALESCE(d.cancellations, 0) AS cancellations,
       round(100.0 * d.cancellations / NULLIF(d.requests, 0), 2) AS cancellation_pct
FROM tariffs AS t
JOIN available_offers AS o USING (tariff_id)
LEFT JOIN tariff_demand AS d USING (tariff_id)
WHERE t.is_active
ORDER BY requests DESC, t.tariff_id;

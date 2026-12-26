-- Бесплатные AI-разборы в EdTech: запуск, A/B-тест и юнит-экономика.
-- PostgreSQL. Каждый блок запускается отдельно и только читает данные.
-- Имена схемы и таблиц соответствуют учебному ноутбуку.

-- 1. Проверки данных перед расчётом. Ожидается 0 во всех колонках.
WITH test_users AS (
    SELECT user_id, ab_group
    FROM unit_economics_case.experiment_groups
    WHERE assigned_date >= DATE '2026-11-01'
      AND assigned_date < DATE '2026-11-02'
),
requests AS (
    SELECT *
    FROM unit_economics_case.experiment_ai_requests
    WHERE request_date >= DATE '2026-11-01'
      AND request_date < DATE '2026-11-15'
)
SELECT
    (SELECT COUNT(*) - COUNT(DISTINCT user_id) FROM test_users)
        AS duplicate_or_missing_assignment_ids,
    (SELECT COUNT(*) FROM test_users
     WHERE ab_group IS NULL OR ab_group NOT IN ('контроль', 'тест'))
        AS invalid_groups,
    (SELECT COUNT(*) - COUNT(DISTINCT request_id) FROM requests)
        AS duplicate_or_missing_request_ids,
    (SELECT COUNT(*) - COUNT(DISTINCT model) FROM unit_economics_case.ai_model_prices)
        AS duplicate_or_missing_price_keys,
    (SELECT COUNT(*) FROM requests AS r
     WHERE billable = 1 AND NOT EXISTS (
         SELECT 1
         FROM unit_economics_case.ai_model_prices AS p
         WHERE p.model = r.model
           AND p.input_rub_per_million IS NOT NULL AND p.output_rub_per_million IS NOT NULL
     )) AS billable_requests_without_price,
    (SELECT COUNT(*) FROM requests
     WHERE shown IS NULL OR billable IS NULL
        OR shown NOT IN (0, 1) OR billable NOT IN (0, 1)
        OR (billable = 1 AND (
            input_tokens IS NULL OR output_tokens IS NULL
            OR input_tokens < 0 OR output_tokens < 0
        ))) AS invalid_request_fields,
    (SELECT COUNT(*) FROM requests AS r
     WHERE NOT EXISTS (SELECT 1 FROM test_users AS u WHERE u.user_id = r.user_id))
        AS requests_without_assignment,
    (SELECT COUNT(*) - COUNT(DISTINCT parameter) FROM unit_economics_case.case2_parameters)
        AS duplicate_or_missing_parameter_keys;

-- 2. Историческая когорта. Окно одинаковое для всех: 1–14 октября.
WITH cohort AS (
    SELECT DISTINCT user_id
    FROM unit_economics_case.historical_users
    WHERE registration_date >= DATE '2026-10-01'
      AND registration_date < DATE '2026-10-02'
),
paid AS (
    SELECT DISTINCT user_id
    FROM unit_economics_case.historical_payments
    WHERE payment_date >= DATE '2026-10-01'
      AND payment_date < DATE '2026-10-15'
      AND status = 'успешен'
),
activity AS (
    SELECT user_id, BOOL_OR(errors_count > 0) AS had_error
    FROM unit_economics_case.historical_activity
    WHERE event_date >= DATE '2026-10-01'
      AND event_date < DATE '2026-10-15'
    GROUP BY user_id
)
SELECT COUNT(*) AS registered,
       COUNT(p.user_id) AS paid_users,
       ROUND(100.0 * COUNT(p.user_id) / NULLIF(COUNT(*), 0), 2) AS conversion_pct,
       COUNT(a.user_id) AS active_users,
       ROUND(100.0 * COUNT(a.user_id) / NULLIF(COUNT(*), 0), 2) AS active_pct,
       COUNT(*) FILTER (WHERE a.had_error) AS users_with_errors,
       ROUND(100.0 * COUNT(*) FILTER (WHERE a.had_error)
             / NULLIF(COUNT(*), 0), 2) AS users_with_errors_pct
FROM cohort AS c
LEFT JOIN paid AS p USING (user_id)
LEFT JOIN activity AS a USING (user_id);

-- 3. Прогноз до теста. Читаем параметры по ключу, а не по номеру строки.
WITH parameters AS (
    SELECT MAX(value::numeric) FILTER (WHERE parameter = 'Цена подписки') AS price,
           MAX(value::numeric) FILTER (
               WHERE parameter = 'Банковская комиссия за оплату (эквайринг)'
           ) AS acquiring_rate,
           MAX(value::numeric) FILTER (
               WHERE parameter = 'Переменная себестоимость платного месяца'
           ) AS service_cost,
           MAX(value::numeric) FILTER (WHERE parameter = 'Ожидаемый прирост конверсии') AS uplift,
           MAX(value::numeric) FILTER (WHERE parameter = 'Плановое число бесплатных разборов') AS reviews,
           MAX(value::numeric) FILTER (WHERE parameter = 'Прогноз стоимости одного разбора') AS review_cost,
           MAX(value::numeric) FILTER (WHERE parameter = 'Аудитория запуска') AS audience,
           MAX(value::numeric) FILTER (WHERE parameter = 'Разработка функции')
           + MAX(value::numeric) FILTER (WHERE parameter = 'Дополнительное обслуживание') AS launch_cost
    FROM unit_economics_case.case2_parameters
),
forecast AS (
    SELECT *,
           price * (1 - acquiring_rate) - service_cost AS contribution_per_payment,
           audience * uplift AS extra_first_payments,
           audience * reviews * review_cost AS forecast_ai_cost
    FROM parameters
)
SELECT audience,
       ROUND(price * acquiring_rate, 2) AS acquiring_rub,
       contribution_per_payment AS contribution_per_payment_rub,
       uplift * 100 AS forecast_uplift_pp,
       extra_first_payments,
       ROUND(extra_first_payments * contribution_per_payment, 2) AS extra_subscription_contribution_rub,
       forecast_ai_cost AS forecast_ai_cost_rub,
       launch_cost AS launch_cost_rub,
       ROUND(extra_first_payments * contribution_per_payment - forecast_ai_cost - launch_cost, 2)
           AS forecast_launch_effect_rub,
       ROUND(100 * (forecast_ai_cost + launch_cost) / NULLIF(audience * contribution_per_payment, 0), 3)
           AS break_even_uplift_pp,
       ROUND(extra_first_payments * contribution_per_payment - 2 * forecast_ai_cost - launch_cost, 2)
           AS launch_effect_if_review_cost_doubles_rub
FROM forecast;

-- 4. A/B-тест 1–14 ноября. Знаменатель — все назначенные пользователи.
-- Сначала приводим попытки оплаты и AI-вызовы к уровню пользователя.
-- Так JOIN не размножает события пользователей с несколькими попытками.
WITH assigned AS (
    SELECT user_id, ab_group
    FROM unit_economics_case.experiment_groups
    WHERE assigned_date >= DATE '2026-11-01'
      AND assigned_date < DATE '2026-11-02'
      AND ab_group IN ('контроль', 'тест')
),
paid AS (
    SELECT DISTINCT user_id
    FROM unit_economics_case.experiment_payments
    WHERE payment_date >= DATE '2026-11-01'
      AND payment_date < DATE '2026-11-15'
      AND status = 'успешен'
),
ai_by_user AS (
    SELECT r.user_id,
           SUM((r.input_tokens::numeric * p.input_rub_per_million::numeric
                + r.output_tokens::numeric * p.output_rub_per_million::numeric) / 1000000)
               AS ai_cost
    FROM unit_economics_case.experiment_ai_requests AS r
    JOIN unit_economics_case.ai_model_prices AS p USING (model)
    WHERE r.request_date >= DATE '2026-11-01'
      AND r.request_date < DATE '2026-11-15'
      AND r.billable = 1
    GROUP BY r.user_id
),
parameters AS (
    SELECT MAX(value::numeric) FILTER (WHERE parameter = 'Цена подписки')
           * (1 - MAX(value::numeric) FILTER (
               WHERE parameter = 'Банковская комиссия за оплату (эквайринг)'
           ))
           - MAX(value::numeric) FILTER (
               WHERE parameter = 'Переменная себестоимость платного месяца'
           ) AS contribution_per_payment,
           MAX(value::numeric) FILTER (WHERE parameter = 'Аудитория запуска') AS audience,
           MAX(value::numeric) FILTER (WHERE parameter = 'Разработка функции')
           + MAX(value::numeric) FILTER (WHERE parameter = 'Дополнительное обслуживание') AS launch_cost
    FROM unit_economics_case.case2_parameters
),
totals AS (
    SELECT a.ab_group,
           COUNT(*) AS users,
           COUNT(p.user_id) AS payers,
           COALESCE(SUM(ai.ai_cost), 0) AS ai_cost
    FROM assigned AS a
    LEFT JOIN paid AS p USING (user_id)
    LEFT JOIN ai_by_user AS ai USING (user_id)
    GROUP BY a.ab_group
),
metrics AS (
    SELECT *,
           payers::numeric / NULLIF(users, 0) AS conversion,
           ai_cost / NULLIF(users, 0) AS ai_cost_per_user,
           (payers * contribution_per_payment - ai_cost) / NULLIF(users, 0)
               AS contribution_per_user
    FROM totals
    CROSS JOIN parameters
),
comparison AS (
    SELECT c.users AS control_users, t.users AS test_users,
           c.payers AS control_payers, t.payers AS test_payers,
           c.conversion AS control_cr, t.conversion AS test_cr,
           c.ai_cost AS control_ai_cost, t.ai_cost AS test_ai_cost,
           c.ai_cost_per_user AS control_ai_per_user, t.ai_cost_per_user AS test_ai_per_user,
           c.contribution_per_user AS control_contribution, t.contribution_per_user AS test_contribution,
           t.conversion - c.conversion AS uplift,
           SQRT(t.conversion * (1 - t.conversion) / NULLIF(t.users, 0)
              + c.conversion * (1 - c.conversion) / NULLIF(c.users, 0)) AS uplift_se,
           t.audience, t.launch_cost
    FROM metrics AS c
    CROSS JOIN metrics AS t
    WHERE c.ab_group = 'контроль' AND t.ab_group = 'тест'
)
-- 95%-й интервал разницы долей по нормальному приближению, как в ноутбуке.
SELECT metric, unit,
       ROUND(control_value, 2) AS control_value,
       ROUND(test_value, 2) AS test_value,
       ROUND(difference, 2) AS test_minus_control
FROM comparison AS x
CROSS JOIN LATERAL (
    VALUES
    (1, 'Назначенные пользователи', 'чел.', x.control_users, x.test_users, x.test_users - x.control_users),
    (2, 'Пользователи с первой оплатой', 'чел.', x.control_payers, x.test_payers, x.test_payers - x.control_payers),
    (3, 'Конверсия в первую оплату', '% / п.п.', 100 * x.control_cr, 100 * x.test_cr, 100 * x.uplift),
    (4, 'Нижняя граница 95% ДИ прироста', 'п.п.', NULL, NULL, 100 * (x.uplift - 1.96 * x.uplift_se)),
    (5, 'Верхняя граница 95% ДИ прироста', 'п.п.', NULL, NULL, 100 * (x.uplift + 1.96 * x.uplift_se)),
    (6, 'Суммарные AI-расходы', 'руб.', x.control_ai_cost, x.test_ai_cost, x.test_ai_cost - x.control_ai_cost),
    (7, 'AI-расходы на назначенного', 'руб.', x.control_ai_per_user, x.test_ai_per_user,
        x.test_ai_per_user - x.control_ai_per_user),
    (8, 'Вклад на назначенного за вычетом AI', 'руб.', x.control_contribution, x.test_contribution,
        x.test_contribution - x.control_contribution),
    (9, 'Сценарий запуска с фиксированными затратами', 'руб.', NULL, NULL,
        (x.test_contribution - x.control_contribution) * x.audience - x.launch_cost)
) AS report (position, metric, unit, control_value, test_value, difference)
ORDER BY position;

-- 5. Стоимость AI по видам разбора и моделям. Оплаченный вызов != показанный разбор.
-- Для стоимости показа делим стоимость всех вызовов на уникальные interaction_id с показом.
WITH priced AS (
    SELECT r.analysis_type, r.model, r.interaction_id, r.shown, r.billable,
           CASE WHEN r.billable = 1 THEN
               (r.input_tokens::numeric * p.input_rub_per_million::numeric
                + r.output_tokens::numeric * p.output_rub_per_million::numeric) / 1000000
                ELSE 0 END AS request_cost
    FROM unit_economics_case.experiment_ai_requests AS r
    LEFT JOIN unit_economics_case.ai_model_prices AS p USING (model)
    WHERE r.request_date >= DATE '2026-11-01'
      AND r.request_date < DATE '2026-11-15'
),
costs AS (
    SELECT analysis_type, model, GROUPING(analysis_type, model) AS level,
           COUNT(*) AS api_calls,
           COUNT(DISTINCT interaction_id) FILTER (WHERE shown = 1) AS shown_reviews,
           COUNT(*) FILTER (WHERE billable = 1 AND shown <> 1) AS paid_unshown_calls,
           SUM(request_cost) AS total_cost,
           COALESCE(SUM(request_cost) FILTER (WHERE billable = 1 AND shown <> 1), 0) AS paid_unshown_cost
    FROM priced
    GROUP BY GROUPING SETS ((analysis_type, model), (analysis_type), (model), ())
)
SELECT COALESCE(analysis_type, 'все виды') AS analysis_type,
       COALESCE(model, 'все модели') AS model,
       api_calls, shown_reviews, paid_unshown_calls,
       ROUND(total_cost, 2) AS ai_cost_rub,
       ROUND(paid_unshown_cost, 2) AS paid_unshown_cost_rub,
       ROUND(total_cost / NULLIF(shown_reviews, 0), 2) AS cost_per_shown_rub,
       ROUND((total_cost - paid_unshown_cost) / NULLIF(shown_reviews, 0), 2)
           AS cost_per_shown_excluding_unshown_rub
FROM costs
ORDER BY level DESC, analysis_type, model;

-- 6. План и факт использования бесплатного AI среди назначенных в тест.
WITH test_users AS (
    SELECT DISTINCT user_id
    FROM unit_economics_case.experiment_groups
    WHERE assigned_date >= DATE '2026-11-01'
      AND assigned_date < DATE '2026-11-02'
      AND ab_group = 'тест'
),
actual AS (
    SELECT COUNT(DISTINCT r.interaction_id) FILTER (WHERE r.shown = 1) AS shown_reviews,
           SUM(CASE WHEN r.billable = 1 THEN
               (r.input_tokens::numeric * p.input_rub_per_million::numeric
                + r.output_tokens::numeric * p.output_rub_per_million::numeric) / 1000000
               ELSE 0 END) AS free_ai_cost
    FROM unit_economics_case.experiment_ai_requests AS r
    JOIN test_users USING (user_id)
    LEFT JOIN unit_economics_case.ai_model_prices AS p USING (model)
    WHERE r.request_date >= DATE '2026-11-01'
      AND r.request_date < DATE '2026-11-15'
      AND r.analysis_type = 'бесплатный разбор'
),
forecast AS (
    SELECT MAX(value::numeric) FILTER (WHERE parameter = 'Плановое число бесплатных разборов')
               AS planned_reviews_per_user,
           MAX(value::numeric) FILTER (WHERE parameter = 'Прогноз стоимости одного разбора')
               AS planned_cost_per_shown
    FROM unit_economics_case.case2_parameters
)
SELECT shown_reviews,
       planned_reviews_per_user,
       ROUND(shown_reviews::numeric / NULLIF((SELECT COUNT(*) FROM test_users), 0), 3)
           AS actual_reviews_per_user,
       planned_cost_per_shown AS planned_cost_per_shown_rub,
       ROUND(free_ai_cost / NULLIF(shown_reviews, 0), 2) AS actual_cost_per_shown_rub
FROM actual
CROSS JOIN forecast;

-- 7. Конверсия по каналу и варианту. Это описательный срез, а не оценка причинного эффекта канала.
WITH paid AS (
    SELECT DISTINCT user_id
    FROM unit_economics_case.experiment_payments
    WHERE payment_date >= DATE '2026-11-01'
      AND payment_date < DATE '2026-11-15'
      AND status = 'успешен'
)
SELECT g.acquisition_channel,
       COALESCE(g.ab_group, 'все группы') AS ab_group,
       COUNT(*) AS users,
       COUNT(p.user_id) AS payers,
       ROUND(100.0 * COUNT(p.user_id) / NULLIF(COUNT(*), 0), 2) AS conversion_pct
FROM unit_economics_case.experiment_groups AS g
LEFT JOIN paid AS p USING (user_id)
WHERE g.assigned_date >= DATE '2026-11-01'
  AND g.assigned_date < DATE '2026-11-02'
  AND g.ab_group IN ('контроль', 'тест')
GROUP BY GROUPING SETS ((g.acquisition_channel), (g.acquisition_channel, g.ab_group))
ORDER BY g.acquisition_channel, GROUPING(g.ab_group) DESC, g.ab_group;

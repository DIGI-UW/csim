# Correct measures and filters that the reviewed dashboard carried over.
# Definitions and their sources are in METRICS.md.
require 'json'

module MetricCorrections
  ASB = 'SUM(CASE WHEN i.ucx_positive = 1 AND i.sign_symp = 0 THEN 1 ELSE 0 END)'.freeze
  ASB_TREATED = 'SUM(CASE WHEN i.ucx_positive = 1 AND i.sign_symp = 0 AND i.tx___1 = 0 THEN 1 ELSE 0 END)'.freeze
  POSITIVE = 'SUM(CASE WHEN i.ucx_positive = 1 THEN 1 ELSE 0 END)'.freeze

  HOSPITAL = "hosp_code ~ '^[0-9]+([.][0-9]+)?$'".freeze
  ONE_SELECTION = "{{ filter_values('hosp_code') | length }} = 1 AND #{HOSPITAL}".freeze
  LATEST_TABLES = ['Inappropriate UTI diagnosis (latest month comparison) - Ind', 'Abx duration (latest comparison) - Ind'].freeze

  # Twelve calendar months ending with the current one.
  ROLLING_YEAR = "DATETRUNC(DATEADD(DATETIME('today'), -11, MONTH), MONTH) : DATETRUNC(DATEADD(DATETIME('today'), 1, MONTH), MONTH)".freeze

  module_function

  # A pattern that stops matching means the source changed, so stop the build.
  def replace!(text, pattern, replacement, count)
    found = text.scan(pattern).length
    raise "Expected #{count} matches for #{pattern.inspect}, found #{found}" unless found == count

    text.gsub!(pattern) { replacement }
  end

  def asb_rates!(sql)
    replace!(sql, /#{Regexp.escape(ASB)}::FLOAT \/\s*NULLIF\(COUNT\(\*\), 0\) AS prev\b/,
             "#{ASB}::FLOAT /\n            NULLIF(#{POSITIVE}, 0) AS prev", 2)
    replace!(sql, /SUM\(CASE WHEN i\.tx___1 = 0 THEN 1 ELSE 0 END\)::FLOAT \/\s*NULLIF\(COUNT\(\*\), 0\) AS txrate\b/,
             "#{ASB_TREATED}::FLOAT /\n            NULLIF(#{ASB}, 0) AS txrate", 2)
    # A hospital without eligible patients has no rate and must not add weight.
    %w[prev txrate].each do |rate|
      replace!(sql, "SUM(#{rate} * ucsub) / NULLIF(SUM(ucsub), 0)",
               "SUM(#{rate} * ucsub) / NULLIF(SUM(CASE WHEN #{rate} IS NOT NULL THEN ucsub ELSE 0 END), 0)", 2)
    end
  end

  def antibiotics!(sql)
    # Old forms tick the drug without ticking tx___7.
    replace!(sql, 'i.tx___7 = 1 AND (', '(', 2)
    replace!(sql, /ranked AS \(\s*SELECT\s*\*,\s*ROW_NUMBER\(\) OVER \(.*?\) AS rnk\s*FROM all_levels\s*\)\s*SELECT.*?FROM ranked\s*WHERE rnk <= 3\s*ORDER BY month_date, hosp_code, location_code, rnk/m,
             "unranked AS (\n    SELECT * FROM all_levels\n)\n\nSELECT\n    hosp_num, hosp_code, state,\n    location_name, location_code, month_date,\n    antibiotic_name, prescription_count\nFROM unranked", 1)
    replace!(sql, "), observed AS (\n  SELECT * FROM csim_source WHERE TRUE\n", "), selected AS (\n  SELECT * FROM csim_source WHERE TRUE\n", 1)
    # Rank whole displayed periods, so a quarter keeps every month of its top drugs.
    replace!(sql, "), bounds AS (\n", <<~SQL, 1)
      ), period_rank AS (
        SELECT hosp_code, location_code, antibiotic_name,
               date_trunc('{{ grain }}', month_date) AS period_start,
               ROW_NUMBER() OVER (
                 PARTITION BY hosp_code, location_code, date_trunc('{{ grain }}', month_date)
                 ORDER BY SUM(prescription_count) DESC, antibiotic_name
               ) AS rnk
        FROM selected
        GROUP BY hosp_code, location_code, antibiotic_name, date_trunc('{{ grain }}', month_date)
      ), observed AS (
        SELECT s.*, r.rnk
        FROM selected s
        JOIN period_rank r ON r.hosp_code = s.hosp_code
          AND r.location_code IS NOT DISTINCT FROM s.location_code
          AND r.antibiotic_name = s.antibiotic_name
          AND r.period_start = date_trunc('{{ grain }}', s.month_date)
        WHERE r.rnk <= 3
      ), bounds AS (
    SQL
    replace!(sql, "WITH csim_source AS (\n", "{% set grain = {'P1M': 'month', 'P3M': 'quarter', 'P1Y': 'year'}.get(time_grain, 'month') %}\nWITH csim_source AS (\n", 1)
  end

  def dataset!(dataset)
    sql = dataset.fetch('sql').dup
    case dataset.fetch('table_name')
    when 'UTI Aggregate ALL DATA'
      asb_rates!(sql)
      replace!(sql, 'AND o.location_code = d.location_code', 'AND o.location_code IS NOT DISTINCT FROM d.location_code', 1)
    when 'UTI Aggregate Overall Performance Bar Charts' then asb_rates!(sql)
    when 'UTI Top Abx - Ind' then antibiotics!(sql)
    end
    dataset['sql'] = sql
  end

  # Superset keeps a second copy of the filters and row limit in query_context.
  def chart!(chart)
    context = JSON.parse(chart['query_context']) unless chart['query_context'].to_s.empty?
    forms = [chart.fetch('params'), context && context['form_data']].compact
    queries = context ? context.fetch('queries') : []

    if LATEST_TABLES.include?(chart.fetch('slice_name'))
      forms.each do |form|
        filter = form.fetch('adhoc_filters').find { |item| item['sqlExpression'] == ONE_SELECTION }
        raise "Missing selection filter in #{chart['slice_name']}" unless filter
        filter['sqlExpression'] = HOSPITAL.dup
      end
      queries.each { |query| query['extras']['where'] = "(#{HOSPITAL})" }
      description = chart.fetch('description').dup
      replace!(description, 'Choose one numeric hospital in Hospital and State. The table shows that hospital’s latest available reporting month and compares it',
               'Choose one or more hospitals in Hospital and State. Each row shows a hospital’s latest available reporting month and compares it', 1)
      chart['description'] = description
    elsif chart.fetch('viz_type').start_with?('echarts_timeseries')
      (forms + queries).each { |item| item['row_limit'] = 10_000 }
    end
    chart['query_context'] = JSON.generate(context) if context
  end

  def dashboard!(dashboard)
    filters = dashboard.fetch('metadata').fetch('native_filter_configuration').to_h { |item| [item['name'], item] }
    # Without one location, totals count every location and "All locations" together.
    ['Location of Urine Culture Collection', 'Cohort/State'].each do |name|
      filters.fetch(name).fetch('controlValues')['enableEmptyFilter'] = true
    end
    filters.fetch('Time Period')['defaultDataMask'] = {
      'extraFormData' => { 'time_range' => ROLLING_YEAR }, 'filterState' => { 'value' => ROLLING_YEAR }
    }

    nodes = dashboard.fetch('position')
    nodes.fetch('MARKDOWN-dmqWGw3wWo5dFYGn-enHs').fetch('meta')['code'] = <<~TEXT
      |   |
      |:---:|
      | Treated patients with no symptoms and a positive urine culture, plus treated patients with no symptoms, a negative urine culture and a positive urinalysis (pyuria or nitrituria) |
      | ______________________________________________________________________|
      | All treated patients with a positive urine culture, plus treated patients with no symptoms, a negative urine culture and a positive urinalysis (pyuria or nitrituria) |
    TEXT
    replace!(nodes.fetch('MARKDOWN-mGg-oVONg4-41Dujtvdc_').fetch('meta').fetch('code'),
             'with urinalysis rather than urine culture data.', 'with urinalysis as well as urine culture data.', 1)
    %w[MARKDOWN-4LE_6MIsEUYEjgMUcvAyM MARKDOWN-Fkr0aRTAWrrVJZK3ze6b4].each do |id|
      nodes.fetch(id).fetch('meta')['code'] +=
        ' Choose **Your hospital** to fill the hospital charts. Only patients who received an antibiotic are counted.'
    end
  end
end

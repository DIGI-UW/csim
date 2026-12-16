#!/usr/bin/env python3
"""Check every dashboard chart against answers worked out by hand.

Loads the records in data/metric-cases.json into an empty PostgreSQL database,
then runs each package's saved dataset SQL through the chart's own measure,
grouping and filters. Expected values come from the written definitions in
METRICS.md, never from dashboard output.

Entries in knownFailures must fail. One that starts passing is an error, so a
fix has to remove its entry.

    CSIM_METRICS_DSN=postgresql://... python scripts/test_metric_values.py
"""
from datetime import date
from fractions import Fraction
import json
import os
from pathlib import Path
import re
import sys
from types import SimpleNamespace

from jinja2 import Environment, StrictUndefined
import psycopg2
import yaml

ROOT = Path(__file__).resolve().parents[1]
PACKAGES = ['client-update', 'client-update-test', 'client-update-review']
HISTORICAL = ['UTI Individual Historical', 'UTI Individual Historical 2024-2025']
SPEC = json.loads((ROOT / 'data/metric-cases.json').read_text())


def load_records(connection):
    """Create the source tables from the supplied schema and insert the records."""
    schema = (ROOT / 'data/v1_schema_dump.sql').read_text()
    with connection.cursor() as cursor:
        cursor.execute("SELECT to_regnamespace('v1') IS NOT NULL")
        if cursor.fetchone()[0]:
            raise SystemExit('Use an empty database: schema v1 already exists.')
        cursor.execute('CREATE SCHEMA v1')
        for name in ['CSiM Hospitals and States', 'UTI Individual Current', *HISTORICAL]:
            cursor.execute(re.search(r'CREATE TABLE v1\."' + re.escape(name) + r'" \(.*?\n\);', schema, re.S).group())
        cursor.executemany('INSERT INTO v1."CSiM Hospitals and States" (state, hosp, hosp_code) VALUES (%s, %s, %s)', SPEC['lookup'])
        for group in SPEC['records']:
            ticks = [f'tx___{i}' for i in range(1, 8)] + [f'other_tx___{i}' for i in range(1, 13)]
            row = {tick: int(tick in group.get('drugs', [])) for tick in ticks}
            row['tx___1'] = int(not group['treated'])
            row.update({key: group[key] for key in ('hosp_name', 'year', 'month', 'location', 'ucx_positive', 'sign_symp', 'urinalysis')})
            row['duration'] = group.get('duration')
            tables = HISTORICAL
            if group['form'] == 'current':
                row['qi_asb_complete'] = group.get('complete', 2)
                tables = ['UTI Individual Current']
            names = ', '.join(row)
            marks = ', '.join(['%s'] * len(row))
            for table in tables:
                cursor.executemany(f'INSERT INTO v1."{table}" ({names}) VALUES ({marks})', [list(row.values())] * group['n'])


def package(profile):
    root = ROOT / 'dashboard' / profile
    datasets = {item['uuid']: item for item in (yaml.safe_load(p.read_text()) for p in root.glob('datasets/**/*.yaml'))}
    charts = {item['slice_name']: item for item in (yaml.safe_load(p.read_text()) for p in root.glob('charts/*.yaml'))}
    return datasets, charts


def quoted(value):
    return "'" + str(value).replace("'", "''") + "'"


def chart_query(dataset, chart, case):
    """Return the query Superset builds for the chart with the case's filters."""
    params = chart['params']
    start, end = (f'{case[key]} 00:00:00' if key in case else None for key in ('from', 'to'))
    context = {
        'get_time_filter': lambda *_args, **_kwargs: SimpleNamespace(from_expr=start, to_expr=end),
        'filter_values': lambda column, *_args, **_kwargs: case['select'] if column == 'hosp_code' else [],
        'time_grain': case.get('grain'),
        **({'from_dttm': start} if start else {}), **({'to_dttm': end} if end else {}),
    }
    environment = Environment(undefined=StrictUndefined)
    render = lambda text: environment.from_string(text).render(context)
    calculated = {c['column_name']: render(c['expression']) for c in dataset['columns'] if c.get('expression')}
    column = lambda name: f'({calculated[name]})' if name in calculated else '"' + name + '"'
    available = {c['column_name'] for c in dataset['columns']}

    where = []
    if case['select']:
        where.append(f"hosp_code IN ({', '.join(map(quoted, case['select']))})")
    adhoc = params.get('adhoc_filters') or []
    if 'location_name' in available and not any(f.get('subject') == 'location_name' for f in adhoc):
        where.append(f"location_name = {quoted(case.get('location', 'All locations'))}")
    for item in adhoc:
        if item['expressionType'] == 'SQL':
            where.append(f"({render(item['sqlExpression'])})")
        elif item['operator'] != 'TEMPORAL_RANGE':
            where.append(f"{column(item['subject'])} {({'==': '='}).get(item['operator'], item['operator'])} {quoted(item['comparator'])}")

    metrics = [m for m in params.get('metrics') or [params.get('metric')] if m]
    if 'columns' in case:
        assert set(case['columns']) <= set(params['groupby']), 'The table no longer shows a tested column'
        keys, values = ['hosp_code'], [(name, column(name)) for name in case['columns']]
    else:
        x_axis = params.get('x_axis')
        keys = list(params.get('groupby') or [])
        if x_axis and x_axis not in keys:
            keys.insert(1 if keys else 0, x_axis)
        values = [(m['label'], m['sqlExpression'] if m['expressionType'] == 'SQL' else f"{m['aggregate']}({column(m['column']['column_name'])})") for m in metrics]
    fields = [column(key) for key in keys]
    sql = f"SELECT {', '.join(fields + [expression for _, expression in values])} FROM ({render(dataset['sql']).strip().rstrip(';')}) AS chart"
    if where:
        sql += ' WHERE ' + ' AND '.join(where)
    if fields and 'columns' not in case:
        sql += ' GROUP BY ' + ', '.join(fields)
    return sql.replace('%', '%%'), keys, [label for label, _ in values]


def observed(connection, dataset, chart, case):
    sql, keys, labels = chart_query(dataset, chart, case)
    with connection.cursor() as cursor:
        cursor.execute(sql, ())
        rows = cursor.fetchall()
    result = {}
    for row in rows:
        prefix = [str(value) for value in row[:len(keys)]]
        for label, value in zip(labels, row[len(keys):]):
            name = '|'.join(prefix + ([label] if len(labels) > 1 or 'columns' in case else [])) or 'value'
            assert name not in result, f'{name} appears twice'
            result[name] = value
    return result


def expected_value(text):
    if text is None or text.startswith('='):
        return text and text[1:]
    if re.fullmatch(r'\d{4}-\d\d-\d\d', text):
        return date.fromisoformat(text)
    assert re.fullmatch(r'[\d\s+*/().]+', text), text
    return eval(re.sub(r'\d+', r'Fraction(\g<0>)', text), {'Fraction': Fraction})


def differences(case, actual):
    # Rows with no value are calendar gaps, not results.
    missing = object()
    problems = []
    for name, text in case['expect'].items():
        wanted, got = expected_value(text), actual.get(name, missing)
        if got is missing:
            problems.append(f'{name}: expected {text}, no row returned')
        elif isinstance(wanted, Fraction) and got is not None:
            if abs(float(got) - float(wanted)) > 1e-9:
                problems.append(f'{name}: expected {float(wanted):.6g} ({text}), got {float(got):.6g}')
        elif got != wanted:
            problems.append(f'{name}: expected {text}, got {got}')
    problems += [f'{name}: unexpected value {value}' for name, value in actual.items() if name not in case['expect'] and value is not None]
    return problems


def main():
    failures = SPEC['knownFailures']
    unknown = set(failures) - {case['id'] for case in SPEC['cases']}
    assert not unknown, f'Known failures without a case: {unknown}'
    errors = 0
    connection = psycopg2.connect(os.environ['CSIM_METRICS_DSN'])
    try:
        load_records(connection)
        for profile in PACKAGES:
            datasets, charts = package(profile)
            untested = set(charts) - {case['chart'] for case in SPEC['cases']}
            assert not untested, f'{profile}: charts without a known value: {sorted(untested)}'
            for case in SPEC['cases']:
                chart = charts[case['chart']]
                problems = differences(case, observed(connection, datasets[chart['dataset_uuid']], chart, case))
                known = case['id'] in failures
                status = ('known failure' if known else 'FAIL') if problems else ('FIXED, remove from knownFailures' if known else 'ok')
                errors += bool(problems) != known
                print(f'{profile}: {case["id"]}: {status}')
                if problems and not known:
                    print('    ' + case['why'])
                if problems:
                    print('\n'.join('    ' + item for item in problems))
    finally:
        connection.rollback()
        connection.close()
    print(f'{len(SPEC["cases"])} cases in {len(PACKAGES)} packages, {len(failures)} known failures, {errors} unexpected.')
    return bool(errors)


if __name__ == '__main__':
    sys.exit(main())

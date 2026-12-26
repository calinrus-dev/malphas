+++
id = "hygiene-and-charts-gates"
title = "File-size budget, canonical naming, and chart sync gates"
kind = "invariant"
tags = [
    "hygiene",
    "charts",
    "nomenclature",
    "security",
]
paths = [
    "scripts/check_hygiene.py",
    "scripts/update_status_charts.py",
    "docs/maturity.json",
]
created = "2026-12-21T18:31:38Z"
updated = "2026-12-21T18:31:38Z"
+++

Keep engine source files `<= 800` lines (`check_hygiene.py` warns `> 800`, fails `> 850`), enforce canonical naming (`Sirius` GI, `Planar ECS`, `Malphas Workbench`, no internal version suffixes or devlog labels), keep the README Status table synced (`python3 scripts/update_status_charts.py --check`), and run `gitleaks` before commits.

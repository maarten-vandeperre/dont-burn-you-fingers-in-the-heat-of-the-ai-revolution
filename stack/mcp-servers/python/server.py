"""
coffee-stock (Python): an MCP server with the stock of the coffee shop's locations.

Built with the official MCP Python SDK (FastMCP), Streamable HTTP transport, stateless, at /mcp.
The Java/Quarkus server in ../java offers exactly the same tools on the same data: register either
one (or both) in the OpenShift AI MCP registry and use it from the Gen AI playground.

  list_shops()                       the coffee shops                          {"shops": [...]}
  get_stock(shop, product?)          stock per product in one shop             {"shop": ..., "stock": [...]}
  find_low_stock(max_percent?)       everything below its reorder level        {"low_stock": [...]}
One JSON object per result (a list would reach the model as one content item per row).

The data is hard-coded (STOCK below), but every read goes through a small repository that behaves,
and is traced, like a PostgreSQL query: a "SELECT ... FROM inventory" span with the OpenTelemetry
database attributes (db.system, db.namespace, db.query.text, ...), the rows as span output, and
40-250 ms of latency. In MLflow and Tempo a tool call therefore looks like
  playground (OGX) -> MCP tools/call -> tool -> SELECT ... (postgresql)
Trace context: the W3C traceparent header of the caller (OGX in the playground) is continued by the
ASGI middleware, so these spans join the playground's trace.
"""

import json
import os
import random
import re
import time

from mcp.server.fastmcp import FastMCP
from opentelemetry import trace
from opentelemetry.exporter.otlp.proto.http.trace_exporter import OTLPSpanExporter
from opentelemetry.instrumentation.asgi import OpenTelemetryMiddleware
from opentelemetry.sdk.resources import Resource
from opentelemetry.sdk.trace import TracerProvider
from opentelemetry.sdk.trace.export import BatchSpanProcessor
from opentelemetry.trace import SpanKind, Status, StatusCode

SERVICE = os.environ.get("OTEL_SERVICE_NAME", "coffee-stock-mcp-python")

# ----------------------------------------------------------------------------- tracing
# OTEL_EXPORTER_OTLP_ENDPOINT (set in the Deployment) points at the demo's trace collector, which
# forwards to MLflow (and Tempo).
provider = TracerProvider(resource=Resource.create({"service.name": SERVICE}))
if os.environ.get("OTEL_TRACES_EXPORTER") == "console":   # local runs: print the spans
    from opentelemetry.sdk.trace.export import ConsoleSpanExporter, SimpleSpanProcessor
    provider.add_span_processor(SimpleSpanProcessor(ConsoleSpanExporter()))
else:
    provider.add_span_processor(BatchSpanProcessor(OTLPSpanExporter()))
trace.set_tracer_provider(provider)
tracer = trace.get_tracer("coffee-stock")


def _json(value):
    return json.dumps(value, default=str)


# ----------------------------------------------------------------------------- the "database"
SHOPS = [
    {"shop_id": "AMS-01", "name": "Amsterdam Centraal", "city": "Amsterdam"},
    {"shop_id": "BRU-01", "name": "Brussels Grand Place", "city": "Brussels"},
    {"shop_id": "GNT-01", "name": "Ghent Korenmarkt", "city": "Ghent"},
    {"shop_id": "ANR-01", "name": "Antwerp Meir", "city": "Antwerp"},
]

# shop_id, product, quantity, unit, reorder_level
_ROWS = [
    ("AMS-01", "espresso beans", 42.0, "kg", 20.0), ("AMS-01", "decaf beans", 3.5, "kg", 5.0),
    ("AMS-01", "whole milk", 120.0, "l", 60.0), ("AMS-01", "oat milk", 14.0, "l", 40.0),
    ("AMS-01", "paper cups", 2600, "pcs", 1500), ("AMS-01", "pumpkin spice syrup", 1.0, "l", 4.0),
    ("BRU-01", "espresso beans", 18.0, "kg", 20.0), ("BRU-01", "decaf beans", 6.0, "kg", 5.0),
    ("BRU-01", "whole milk", 95.0, "l", 60.0), ("BRU-01", "oat milk", 55.0, "l", 40.0),
    ("BRU-01", "paper cups", 900, "pcs", 1500), ("BRU-01", "pumpkin spice syrup", 6.0, "l", 4.0),
    ("GNT-01", "espresso beans", 25.0, "kg", 15.0), ("GNT-01", "decaf beans", 4.0, "kg", 3.0),
    ("GNT-01", "whole milk", 30.0, "l", 40.0), ("GNT-01", "oat milk", 41.0, "l", 30.0),
    ("GNT-01", "paper cups", 1800, "pcs", 1000), ("GNT-01", "pumpkin spice syrup", 2.0, "l", 3.0),
    ("ANR-01", "espresso beans", 31.0, "kg", 20.0), ("ANR-01", "decaf beans", 7.5, "kg", 5.0),
    ("ANR-01", "whole milk", 88.0, "l", 60.0), ("ANR-01", "oat milk", 12.0, "l", 30.0),
    ("ANR-01", "paper cups", 3100, "pcs", 1500), ("ANR-01", "pumpkin spice syrup", 5.0, "l", 3.0),
]
INVENTORY = [dict(zip(("shop_id", "product", "quantity", "unit", "reorder_level"), r)) for r in _ROWS]

DB = {"system": "postgresql", "name": "coffee_inventory", "host": "inventory-db.coffee.svc", "port": 5432,
      "user": "stock_reader"}


def query(sql, params, rows_fn):
    """Runs a "query" against the inventory database: a CLIENT span exactly like the OpenTelemetry
    JDBC / psycopg instrumentation creates one, plus the attributes MLflow shows (span type,
    inputs = SQL + parameters, outputs = rows)."""
    statement = " ".join(sql.split())
    operation = statement.split()[0].upper()
    table = re.search(r"\bFROM\s+(\w+)", statement, re.I).group(1)
    with tracer.start_as_current_span(f"{operation} {DB['name']}.{table}", kind=SpanKind.CLIENT) as span:
        span.set_attributes({
            "db.system": DB["system"], "db.system.name": DB["system"],
            "db.namespace": DB["name"], "db.name": DB["name"], "db.user": DB["user"],
            "db.operation.name": operation, "db.collection.name": table,
            "db.query.text": statement, "db.statement": statement,
            "server.address": DB["host"], "server.port": DB["port"],
            "mlflow.spanType": "RETRIEVER",
            "mlflow.spanInputs": _json({"sql": statement, "params": params}),
        })
        # network round trip + planning + execution: what a real query on a busy database costs
        time.sleep(random.uniform(0.04, 0.25))
        rows = rows_fn()
        span.set_attributes({"db.response.returned_rows": len(rows),
                             "mlflow.spanOutputs": _json(rows)})
        return rows


def shop_by_name(name):
    key = (name or "").strip().lower()
    for s in SHOPS:
        if key in (s["shop_id"].lower(), s["name"].lower(), s["city"].lower()):
            return s
    for s in SHOPS:   # partial match: "Ghent", "grand place", ...
        if key and (key in s["name"].lower() or key in s["city"].lower()):
            return s
    return None


# ----------------------------------------------------------------------------- MCP tools
mcp = FastMCP("coffee-stock", stateless_http=True, json_response=True,
              host="0.0.0.0", port=int(os.environ.get("PORT", "8080")))


@mcp.tool()
def list_shops() -> dict:
    """List the coffee shops (id, name, city) whose stock this server knows."""
    with tracer.start_as_current_span("tool list_shops") as span:
        span.set_attributes({"mlflow.spanType": "TOOL", "mlflow.spanInputs": _json({}),
                             "mcp.server": SERVICE, "mcp.tool.name": "list_shops"})
        result = {"shops": query("SELECT shop_id, name, city FROM shops ORDER BY name", [], lambda: SHOPS)}
        span.set_attribute("mlflow.spanOutputs", _json(result))
        return result


@mcp.tool()
def get_stock(shop: str, product: str = "") -> dict:
    """Current stock of one coffee shop: quantity, unit and reorder level per product.

    shop: shop name, city or id, e.g. "Ghent" or "Amsterdam Centraal".
    product: optional product filter, e.g. "oat milk"; empty for all products.
    """
    with tracer.start_as_current_span("tool get_stock") as span:
        args = {"shop": shop, "product": product}
        span.set_attributes({"mlflow.spanType": "TOOL", "mlflow.spanInputs": _json(args),
                             "mcp.server": SERVICE, "mcp.tool.name": "get_stock"})
        found = query("SELECT shop_id, name, city FROM shops WHERE lower(name) LIKE %s OR lower(city) = %s",
                      [f"%{shop.lower()}%", shop.lower()], lambda: [s for s in [shop_by_name(shop)] if s])
        if not found:
            result = {"error": f"unknown shop '{shop}'", "shops": [s["name"] for s in SHOPS]}
            span.set_status(Status(StatusCode.ERROR, result["error"]))
        else:
            s = found[0]
            p = (product or "").strip().lower()
            rows = query(
                "SELECT product, quantity, unit, reorder_level FROM inventory WHERE shop_id = %s"
                + (" AND lower(product) LIKE %s" if p else "") + " ORDER BY product",
                [s["shop_id"]] + ([f"%{p}%"] if p else []),
                lambda: [{k: r[k] for k in ("product", "quantity", "unit", "reorder_level")}
                         for r in INVENTORY if r["shop_id"] == s["shop_id"] and p in r["product"]])
            result = {"shop": s["name"], "stock": rows}
        span.set_attribute("mlflow.spanOutputs", _json(result))
        return result


@mcp.tool()
def find_low_stock(max_percent: int = 100) -> dict:
    """Products below their reorder level in any shop, lowest first.

    max_percent: only items at or below this percentage of their reorder level (default 100 =
    everything that needs reordering; 50 = only the urgent ones).
    """
    with tracer.start_as_current_span("tool find_low_stock") as span:
        span.set_attributes({"mlflow.spanType": "TOOL", "mlflow.spanInputs": _json({"max_percent": max_percent}),
                             "mcp.server": SERVICE, "mcp.tool.name": "find_low_stock"})
        names = {s["shop_id"]: s["name"] for s in SHOPS}

        def rows():
            out = []
            for r in INVENTORY:
                pct = round(100 * r["quantity"] / r["reorder_level"])
                if r["quantity"] < r["reorder_level"] and pct <= max_percent:
                    out.append({"shop": names[r["shop_id"]], "product": r["product"], "quantity": r["quantity"],
                                "unit": r["unit"], "reorder_level": r["reorder_level"], "percent_of_reorder_level": pct})
            return sorted(out, key=lambda x: x["percent_of_reorder_level"])

        result = {"low_stock": query(
            """SELECT s.name AS shop, i.product, i.quantity, i.unit, i.reorder_level,
                      round(100 * i.quantity / i.reorder_level) AS percent_of_reorder_level
                 FROM inventory i JOIN shops s ON s.shop_id = i.shop_id
                WHERE i.quantity < i.reorder_level AND 100 * i.quantity / i.reorder_level <= %s
                ORDER BY percent_of_reorder_level""", [max_percent], rows)}
        span.set_attribute("mlflow.spanOutputs", _json(result))
        return result


# ----------------------------------------------------------------------------- HTTP app
# /mcp (Streamable HTTP) + /health, wrapped in the OpenTelemetry ASGI middleware: one SERVER span
# per HTTP request that continues the caller's traceparent.
def build_app():
    from starlette.responses import JSONResponse
    from starlette.routing import Route

    app = mcp.streamable_http_app()
    app.router.routes.append(Route("/health", lambda request: JSONResponse({"status": "ok"})))
    # exclude_spans: no extra "http send" / "http receive" spans per ASGI message
    return OpenTelemetryMiddleware(app, excluded_urls="health", exclude_spans=["receive", "send"])


app = build_app()

if __name__ == "__main__":
    import uvicorn
    uvicorn.run(app, host="0.0.0.0", port=int(os.environ.get("PORT", "8080")), log_level="info")

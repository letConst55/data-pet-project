import argparse
import os
import sys
from pathlib import Path

import snowflake.connector
from dotenv import load_dotenv

load_dotenv()

STAGE_NAME = "@TOP_BIKES_DWH.AUDIT.DBT_ARTIFACTS_STAGE"
MANIFEST_LOCAL_PATH = Path("analytics/target/manifest.json").resolve()
PROD_ARTIFACTS_DIR = Path("analytics/prod_artifacts").resolve()


def get_connection():
    return snowflake.connector.connect(
        account=os.environ["SNOWFLAKE_ACCOUNT"],
        user=os.environ["SNOWFLAKE_USER"],
        password=os.environ["SNOWFLAKE_PASSWORD"],
        role=os.getenv("SNOWFLAKE_ROLE", "TRANSFORMER_ROLE"),
        warehouse=os.getenv("SNOWFLAKE_WAREHOUSE", "TRANSFORM_WH"),
        database=os.getenv("SNOWFLAKE_DATABASE", "TOP_BIKES_DWH"),
        schema="AUDIT",
    )


def upload_manifest():
    if not MANIFEST_LOCAL_PATH.exists():
        print(f"Error: {MANIFEST_LOCAL_PATH} not found. Run dbt build/compile first.")
        sys.exit(1)

    with get_connection() as conn:
        with conn.cursor() as cur:
            cur.execute(
                f"PUT 'file://{MANIFEST_LOCAL_PATH.as_posix()}' {STAGE_NAME}/ "
                f"AUTO_COMPRESS=FALSE OVERWRITE=TRUE;"
            )
            print(f"✅ Uploaded manifest.json to {STAGE_NAME}/")


def download_manifest():
    PROD_ARTIFACTS_DIR.mkdir(parents=True, exist_ok=True)
    with get_connection() as conn:
        with conn.cursor() as cur:
            cur.execute(f"LIST {STAGE_NAME}/;")
            files = [row[0] for row in cur.fetchall()]
            if not any(f.endswith("manifest.json") for f in files):
                print(f"⚠️ No manifest.json found in {STAGE_NAME}/ yet.")
                sys.exit(1)

            cur.execute(
                f"GET {STAGE_NAME}/manifest.json 'file://{PROD_ARTIFACTS_DIR.as_posix()}/';"
            )
            print(f"✅ Downloaded prod manifest.json to {PROD_ARTIFACTS_DIR}/manifest.json")


def drop_pr_schema(pr_number: str):
    if not pr_number.isalnum():
        print(f"Error: unsafe PR identifier '{pr_number}'.")
        sys.exit(1)

    schema_name = f"PR_{pr_number}"
    with get_connection() as conn:
        with conn.cursor() as cur:
            cur.execute(f"DROP SCHEMA IF EXISTS TOP_BIKES_DWH.{schema_name} CASCADE;")
            print(f"🧹 Dropped ephemeral CI schema TOP_BIKES_DWH.{schema_name}")


def main():
    parser = argparse.ArgumentParser(description="Manage dbt Slim CI artifacts and PR schemas in Snowflake.")
    subparsers = parser.add_subparsers(dest="command", required=True)

    subparsers.add_parser("upload", help="Upload analytics/target/manifest.json to Snowflake Stage")
    subparsers.add_parser("download", help="Download prod manifest.json into analytics/prod_artifacts/")

    drop_parser = subparsers.add_parser("drop-schema", help="Drop ephemeral PR_<N> schema")
    drop_parser.add_argument("--pr", required=True, help="Pull Request number (e.g., 15 or LOCAL)")

    args = parser.parse_args()
    if args.command == "upload":
        upload_manifest()
    elif args.command == "download":
        download_manifest()
    elif args.command == "drop-schema":
        drop_pr_schema(args.pr)


if __name__ == "__main__":
    main()

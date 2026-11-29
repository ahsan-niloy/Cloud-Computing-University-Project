"""
Aura AML Audit Report Lambda Function
Queries the RDS MySQL ledger over TLS for transfers exceeding the configured CAD
threshold within a lookback window, writes a CSV report to /tmp, uploads it to
the compliance S3 bucket, publishes an SNS summary alert, and emails the CSV via SES.

Author: Ahsan Habib & Kareena (SENG 4620 - Phase 7)
"""

import csv
import json
import logging
import os
from datetime import datetime, timezone
from decimal import Decimal
from email.mime.application import MIMEApplication
from email.mime.multipart import MIMEMultipart
from email.mime.text import MIMEText

import boto3
import pymysql

logger = logging.getLogger()
logger.setLevel(logging.INFO)

# Environment configuration
DB_HOST = os.environ["DB_HOST"]
DB_SECRET_ARN = os.environ["DB_SECRET_ARN"]
DB_NAME = os.environ["DB_NAME"]
REPORT_BUCKET = os.environ["REPORT_BUCKET"]
SNS_TOPIC_ARN = os.environ["SNS_TOPIC_ARN"]
SES_SENDER = os.environ["SES_SENDER"]
SES_RECIPIENT = os.environ["SES_RECIPIENT"]
THRESHOLD = Decimal(os.environ.get("THRESHOLD_CAD", "10000.00"))

CA_BUNDLE = os.path.join(os.path.dirname(__file__), "global-bundle.pem")

# Reusable AWS SDK clients for warm Lambda invocations
secretsmanager = boto3.client("secretsmanager")
s3 = boto3.client("s3")
sns = boto3.client("sns")
sesv2 = boto3.client("sesv2")

FLAGGED_TRANSFERS_SQL = """
SELECT transfer_id, transferred_at, from_customer, to_customer, amount_cad
FROM transfers
WHERE amount_cad > %s
  AND transferred_at >= NOW() - INTERVAL %s HOUR
ORDER BY amount_cad DESC
"""

CSV_COLUMNS = [
    "transfer_id",
    "transferred_at",
    "from_customer",
    "to_customer",
    "amount_cad",
]

MIN_LOOKBACK_HOURS = 1
MAX_LOOKBACK_HOURS = 87600


def get_db_credentials():
    """Retrieve database credentials from AWS Secrets Manager."""
    response = secretsmanager.get_secret_value(SecretId=DB_SECRET_ARN)
    return json.loads(response["SecretString"])


def fetch_flagged_transfers(creds, lookback_hours):
    """Query RDS over TLS for transfers above the threshold in the lookback window."""
    conn = pymysql.connect(
        host=DB_HOST,
        user=creds["username"],
        password=creds["password"],
        database=DB_NAME,
        ssl={"ca": CA_BUNDLE},
        connect_timeout=5,
        cursorclass=pymysql.cursors.DictCursor,
    )
    try:
        with conn.cursor() as cur:
            cur.execute(FLAGGED_TRANSFERS_SQL, (THRESHOLD, lookback_hours))
            rows = cur.fetchall()
        return rows
    finally:
        conn.close()


def write_csv(rows, path):
    """Write flagged transfers to a CSV file in /tmp with formatted types."""
    with open(path, "w", newline="") as f:
        writer = csv.DictWriter(f, fieldnames=CSV_COLUMNS)
        writer.writeheader()
        for row in rows:
            writer.writerow(
                {
                    "transfer_id": row["transfer_id"],
                    "transferred_at": row["transferred_at"].strftime("%Y-%m-%d %H:%M:%S"),
                    "from_customer": row["from_customer"],
                    "to_customer": row["to_customer"],
                    "amount_cad": f"{row['amount_cad']:.2f}",
                }
            )


def upload_report(path, key):
    """Upload the CSV report to the compliance S3 bucket with AES256 encryption and SHA256 checksum."""
    s3.upload_file(
        path,
        REPORT_BUCKET,
        key,
        ExtraArgs={
            "ServerSideEncryption": "AES256",
            "ChecksumAlgorithm": "SHA256",
        },
    )


def publish_alert(rows, key):
    """Publish a concise AML alert summary (without PII) to the SNS topic."""
    count = len(rows)
    plural = "s" if count != 1 else ""
    total_cad = sum(row["amount_cad"] for row in rows)
    largest_cad = max(row["amount_cad"] for row in rows)
    report_time_utc = datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M:%S UTC")

    subject = f"Aura AML alert: {count} transfer{plural} over ${THRESHOLD:,.2f} CAD"
    lines = [
        f"Flagged transfers: {count}",
        f"Total amount: ${total_cad:,.2f} CAD",
        f"Largest transfer: ${largest_cad:,.2f} CAD",
        f"Report time: {report_time_utc}",
        f"Report location: s3://{REPORT_BUCKET}/{key}",
        "",
        "Transfers (ID | Amount CAD | From -> To):",
    ]
    for row in rows:
        lines.append(
            f"- {row['transfer_id']} | ${row['amount_cad']:,.2f} | "
            f"{row['from_customer']} -> {row['to_customer']}"
        )

    response = sns.publish(
        TopicArn=SNS_TOPIC_ARN,
        Subject=subject[:99],
        Message="\n".join(lines),
    )
    return response["MessageId"]


def email_report(path, rows):
    """Send the CSV report as an email attachment using Amazon SES v2."""
    count = len(rows)
    plural = "s" if count != 1 else ""
    total_cad = sum(row["amount_cad"] for row in rows)
    filename = os.path.basename(path)
    report_time_utc = datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M:%S UTC")

    msg = MIMEMultipart()
    msg["Subject"] = f"Aura AML Audit Report: {count} flagged transfer{plural}"
    msg["From"] = SES_SENDER
    msg["To"] = SES_RECIPIENT

    body = (
        f"Attached is the Aura AML audit report generated at {report_time_utc}.\n\n"
        f"Flagged transfers: {count}\n"
        f"Total amount: ${total_cad:,.2f} CAD\n"
        f"Threshold: > ${THRESHOLD:,.2f} CAD\n"
        "All timestamps in the attached CSV are in UTC.\n"
    )
    msg.attach(MIMEText(body, "plain"))

    with open(path, "rb") as f:
        part = MIMEApplication(f.read(), Name=filename)
    part["Content-Disposition"] = f'attachment; filename="{filename}"'
    msg.attach(part)

    response = sesv2.send_email(
        FromEmailAddress=SES_SENDER,
        Destination={"ToAddresses": [SES_RECIPIENT]},
        Content={"Raw": {"Data": msg.as_bytes()}},
    )
    return response["MessageId"]


def lambda_handler(event, context):
    """Entry point for the scheduled AML audit report Lambda."""
    try:
        lookback_hours = int((event or {}).get("lookback_hours", 24))
        if not (MIN_LOOKBACK_HOURS <= lookback_hours <= MAX_LOOKBACK_HOURS):
            raise ValueError(
                f"lookback_hours must be between {MIN_LOOKBACK_HOURS} and {MAX_LOOKBACK_HOURS}"
            )

        report_stamp = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H%M%SZ")

        creds = get_db_credentials()
        rows = fetch_flagged_transfers(creds, lookback_hours)

        if not rows:
            logger.info(f"No transfers over threshold in last {lookback_hours}h")
            return {"flagged": 0}

        path = f"/tmp/aura-audit-{report_stamp}.csv"
        key = f"audit-reports/aura-audit-{report_stamp}.csv"

        write_csv(rows, path)
        upload_report(path, key)
        sns_message_id = publish_alert(rows, key)
        ses_message_id = email_report(path, rows)

        total_cad = sum(row["amount_cad"] for row in rows)
        summary = {
            "flagged": len(rows),
            "total_cad": f"{total_cad:.2f}",
            "s3_key": key,
            "sns_message_id": sns_message_id,
            "ses_message_id": ses_message_id,
        }
        logger.info(json.dumps(summary))
        return summary
    except Exception:
        logger.exception("Audit run failed")
        raise
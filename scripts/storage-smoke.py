#!/usr/bin/env python3
"""Check required storage primitives against real emulators, not the disk backend."""
import os
import sys
import time
import uuid


def s3():
    import boto3
    from botocore.exceptions import ClientError
    client = boto3.client("s3", endpoint_url=os.environ["S3_ENDPOINT"],
                          aws_access_key_id=os.environ["S3_ACCESS_KEY"],
                          aws_secret_access_key=os.environ["S3_SECRET_KEY"],
                          region_name="us-east-1")
    bucket = "ceto-probe-" + uuid.uuid4().hex
    key = "head"
    client.create_bucket(Bucket=bucket)
    try:
        first = client.put_object(Bucket=bucket, Key=key, Body=b"abcdef", IfNoneMatch="*")
        assert client.get_object(Bucket=bucket, Key=key, Range="bytes=1-3")["Body"].read() == b"bcd"
        try:
            client.put_object(Bucket=bucket, Key=key, Body=b"wrong", IfNoneMatch="*")
        except ClientError as error:
            assert error.response["ResponseMetadata"]["HTTPStatusCode"] == 412
        else:
            raise AssertionError("Create-if-absent overwrote an object")
        client.put_object(Bucket=bucket, Key=key, Body=b"new", IfMatch=first["ETag"])
        try:
            client.put_object(Bucket=bucket, Key=key, Body=b"stale", IfMatch=first["ETag"])
        except ClientError as error:
            assert error.response["ResponseMetadata"]["HTTPStatusCode"] == 412
        else:
            raise AssertionError("Stale conditional update succeeded")
        assert client.get_object(Bucket=bucket, Key=key)["Body"].read() == b"new"
    finally:
        client.delete_object(Bucket=bucket, Key=key)
        client.delete_bucket(Bucket=bucket)


def azure():
    from azure.core import MatchConditions
    from azure.core.exceptions import ResourceExistsError, ResourceModifiedError
    from azure.storage.blob import BlobServiceClient
    client = BlobServiceClient(os.environ["AZURE_ENDPOINT"],
                              credential={"account_name": os.environ["AZURE_ACCOUNT"],
                                          "account_key": os.environ["AZURE_KEY"]})
    container = client.create_container("ceto-probe-" + uuid.uuid4().hex)
    try:
        blob = container.get_blob_client("head")
        first = blob.upload_blob(b"abcdef", overwrite=False)
        assert blob.download_blob(offset=1, length=3).readall() == b"bcd"
        try:
            blob.upload_blob(b"wrong", overwrite=False)
        except ResourceExistsError:
            pass
        else:
            raise AssertionError("Create-if-absent overwrote a blob")
        blob.upload_blob(b"new", overwrite=True, etag=first["etag"],
                         match_condition=MatchConditions.IfNotModified)
        try:
            blob.upload_blob(b"stale", overwrite=True, etag=first["etag"],
                             match_condition=MatchConditions.IfNotModified)
        except ResourceModifiedError:
            pass
        else:
            raise AssertionError("Stale conditional update succeeded")
        assert blob.download_blob().readall() == b"new"
    finally:
        container.delete_container()


if __name__ == "__main__":
    if len(sys.argv) != 2 or sys.argv[1] not in ("s3", "azure"):
        raise SystemExit("usage: storage-smoke.py s3|azure")
    # Startup readiness only. A failed conformance check is never retried.
    import socket
    from urllib.parse import urlparse
    target = urlparse(os.environ["S3_ENDPOINT" if sys.argv[1] == "s3" else "AZURE_ENDPOINT"])
    for attempt in range(30):
        try:
            with socket.create_connection((target.hostname, target.port), timeout=1):
                break
        except OSError:
            if attempt == 29:
                raise
            time.sleep(1)
    {"s3": s3, "azure": azure}[sys.argv[1]]()
    print(f"PASS: {sys.argv[1]} create-if-absent, range read, conditional update, stale-write rejection")

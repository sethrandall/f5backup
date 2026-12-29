#!/usr/bin/env python

"""
F5 BIG-IP iControl REST API interface.

Provides authentication, system information, configuration change
tracking, UCS backup management, failover status, and certificate
retrieval for F5Backup.
"""

import time
from socket import timeout
from urllib import response
import urllib3
import json
import requests
import os
from urllib.parse import quote
from lib.logsimple import LogSimple


class iControlREST:
    """Interface for communication with an F5 BIG-IP device."""

    def __init__(self, host, username, password, verify_ssl=True, timeout=30, log: LogSimple | None = None):
        """Initialize the device connection parameters."""
        self.host = host
        self.username = username
        self.password = password
        self.base_url = f"https://{host}"
        self.verify_ssl = verify_ssl
        self.timeout = timeout
        self.session = requests.Session()
        self.session.verify = self.verify_ssl
        self.token = None
        self.log = log

        if not verify_ssl:
            urllib3.disable_warnings(urllib3.exceptions.InsecureRequestWarning)

        try:
            self.connect()
        except Exception:
            self.session.close()
            raise

    # ==============================================================
    # Authentication and Session Management
    # ==============================================================

    def connect(self):
        """Authenticate and establish an iControl REST session."""
        if self.token is not None:
            return

        payload = {
            "username": self.username,
            "password": self.password,
            "loginProviderName": "tmos"
        }

        response = self._post(
            "/mgmt/shared/authn/login",
            json=payload
        )

        self.token = response.json()["token"]["token"]

        self.session.headers.update({
            "X-F5-Auth-Token": self.token
        })

    def disconnect(self):
        """Revoke the authentication token and close the session."""
        try:
            if self.token is not None:
                self._delete(
                    f"/mgmt/shared/authz/tokens/{self.token}"
                )
        finally:
            self.token = None
            self.session.headers.pop("X-F5-Auth-Token", None)
            self.session.close()

    # ==============================================================
    # Internal HTTP Request Handling
    # ==============================================================

    def _request(self, method, endpoint, **kwargs):
        """Execute an HTTP request with automatic token renewal."""
        if not endpoint.startswith("/"):
            endpoint = f"/{endpoint}"

        url = f"{self.base_url}{endpoint}"
        kwargs.setdefault("timeout", self.timeout)

        for attempt in range(2):
            try:
                response = self.session.request(method, url, **kwargs)
                response.raise_for_status()
                return response

            except requests.exceptions.HTTPError as e:
                response = e.response

                try:
                    message = response.json().get("message", "")
                except ValueError:
                    message = ""

                if (
                    attempt == 0
                    and endpoint != "/mgmt/shared/authn/login"
                    and response.status_code == 401
                    and message == "X-F5-Auth-Token has expired."
                ):
                    if self.log:
                        self.log.debug("Auth token expired. Reconnecting...")
                    response.close()
                    self.token = None
                    self.session.headers.pop("X-F5-Auth-Token", None)
                    self.connect()
                    continue

                if self.log:
                    self.log.error(
                        f"HTTPError - Status Code: {response.status_code}, "
                        f"Reason: {response.reason}, "
                        f"Body: {response.text}"
                    )

                raise
        
    def _get(self, endpoint, **kwargs):
        """Execute an HTTP GET request."""
        return self._request("GET", endpoint, **kwargs)


    def _post(self, endpoint, **kwargs):
        """Execute an HTTP POST request."""
        return self._request("POST", endpoint, **kwargs)

    def _put(self, endpoint, **kwargs):
        """Execute an HTTP PUT request."""
        return self._request("PUT", endpoint, **kwargs)

    def _delete(self, endpoint, **kwargs):
        """Execute an HTTP DELETE request."""
        return self._request("DELETE", endpoint, **kwargs)


    def _download_file(self, endpoint, destination, chunk_size=1048576):
        start = 0
        total_size = 0
        temp_file = f"{destination}.part"

        try:
            with open(temp_file, "wb") as file:
                while True:
                    end = start + chunk_size - 1

                    if total_size:
                        end = min(end, total_size - 1)

                    response = self._get(
                        endpoint,
                        headers={
                            "Content-Type": "application/octet-stream",
                            "Content-Range": f"{start}-{end}/{total_size}"
                        }
                    )

                    # Parse the returned content range
                    byte_range, file_size = response.headers["Content-Range"].split("/")
                    range_start, range_end = map(int, byte_range.split("-"))
                    file_size = int(file_size)

                    # Validate the total file size
                    if total_size and total_size != file_size:
                        raise RuntimeError("Remote file size changed during download")

                    total_size = file_size

                    # Validate the returned range
                    if (
                        range_start != start
                        or range_end < range_start
                        or range_end > end
                        or range_end >= total_size
                    ):
                        raise RuntimeError("Invalid content range received")

                    # Validate the chunk size
                    if len(response.content) != range_end - range_start + 1:
                        raise RuntimeError("Incomplete file chunk received")

                    file.write(response.content)

                    # Determine the next starting offset
                    start = range_end + 1

                    if start == total_size:
                        break

            # Validate the completed file size
            if os.path.getsize(temp_file) != total_size:
                raise RuntimeError("Downloaded file size does not match remote file size")

            os.replace(temp_file, destination)

            return total_size

        except Exception:
            if os.path.exists(temp_file):
                os.remove(temp_file)

            raise


    # ==============================================================
    # Internal Helpers
    # ==============================================================

    def _parse_stats(self, entries):
        """Extract description fields from nested F5 statistics."""

        data = {}

        for item in entries.values():
            inner_entries = item.get("nestedStats", {}).get("entries", {})

            data.update({
                key: val.get("description")
                for key, val in inner_entries.items()
            })

        return data

    # ==============================================================
    # System Information
    # ==============================================================

    def get_system_info(self):
        """
        Retrieve device hardware and software information.

        Information includes:
            - Model / Platform
            - Hostname
            - Product Category
            - Serial Number
            - Software Version
            - Build
            - Installation Volume
        """

        # Retrieve software version information
        version_entries = self._get(
            "/mgmt/tm/sys/version"
        ).json().get("entries", {})

        version_data = self._parse_stats(version_entries)

        # Retrieve hardware information
        hardware_entries = self._get(
            "/mgmt/tm/sys/hardware"
        ).json().get("entries", {})

        sys_info_entries = (
            hardware_entries
            .get("https://localhost/mgmt/tm/sys/hardware/system-info", {})
            .get("nestedStats", {})
            .get("entries", {})
        )

        platform_entries = (
            hardware_entries
            .get("https://localhost/mgmt/tm/sys/hardware/platform", {})
            .get("nestedStats", {})
            .get("entries", {})
        )

        sys_info_data = self._parse_stats(sys_info_entries)
        platform_data = self._parse_stats(platform_entries)

        # Retrieve active installation volume
        volume_data = self._get(
            "/mgmt/tm/sys/software/volume"
        ).json()

        partition = next(
            (
                item.get("name")
                for item in volume_data.get("items", [])
                if item.get("active")
            ),
            None
        )

        # Retrieve global system settings
        settings_data = self._get(
            "/mgmt/tm/sys/global-settings"
        ).json()

        # Return normalized system information
        return {
            "version": version_data.get("Version"),
            "build": version_data.get("Build"),
            "model": sys_info_data.get("platform"),
            "hostname": settings_data.get("hostname"),
            "type": platform_data.get("marketingName"),
            "serial": sys_info_data.get("bigipChassisSerialNum"),
            "partition": partition
        }

    # ==============================================================
    # Configuration Change Tracking
    # ==============================================================

    def get_config_change_id(self):
        """
        Retrieve the local configuration change identifier.

        Intended to replace the legacy SOAP API call for
        Configsync.LocalConfigTime.
        """
        return int(self._get("/mgmt/tm/sys/db/configsync.localconfigtime").json()["value"])
    
    # ==============================================================
    # UCS Backup Management
    # ==============================================================

    def create_ucs(self, filename="configbackup.ucs", timeout=600):
        """Create a full UCS configuration backup on the device."""

        # Attempt to delete existing UCS backup before creating a new one
        self.delete_ucs(filename)

        response = self._post(
            "/mgmt/tm/task/sys/ucs",
            json={
                "command": "save",
                "name": filename
            }
        ).json()

        task_endpoint = f"/mgmt/tm/task/sys/ucs/{response['_taskId']}"

        response = self._put(
            task_endpoint,
            json={"_taskState":"VALIDATING"}
        )

        if response.status_code != 202:
            raise RuntimeError(
                f"UCS task activation failed: "
                f"HTTP {response.status_code} - {response.text}"
            )
        
        deadline = time.monotonic() + timeout

        while time.monotonic() < deadline:
            try:
                task_status = self._get(task_endpoint).json()
                if task_status.get("_taskState") == "COMPLETED":
                    break
                elif task_status.get("_taskState") == "FAILED":
                    raise RuntimeError(f"UCS backup task failed: {task_status}")
            except requests.exceptions.ReadTimeout:
                pass
            except requests.exceptions.HTTPError as e:
                if e.response.status_code in (400, 404, 500):
                    if self.log: 
                        self.log.debug(
                            f"UCS task polling returned HTTP {e.response.status_code}. "
                            f"Proceeding with archive verification. Response: {e.response.text}"
                        )
                    time.sleep(60)
                    break
                else:
                    raise

            time.sleep(5)
        else:
            raise RuntimeError(f"UCS backup task exceeded {timeout} seconds")

        time.sleep(5)
        ucslist = self._get('mgmt/tm/sys/ucs').json().get("items", [])
        for ucs in ucslist:
            info = ucs.get("apiRawValues", {})
            if os.path.basename(info.get("filename", "")) == filename:
                return ucs

        raise RuntimeError(f"UCS creation failed: Archive {filename} not found")

    def download_ucs(self, destination, filename="configbackup.ucs"):
        endpoint = f"/mgmt/shared/file-transfer/ucs-downloads/{quote(filename, safe='')}"

        return self._download_file(endpoint, destination)

    def delete_ucs(self, filename="configbackup.ucs"):
        """Delete a UCS backup from the remote device."""
        try:
            response = self._delete(f"/mgmt/tm/sys/ucs/{quote(filename, safe='')}")

        except requests.exceptions.HTTPError as e:
            if (
                e.response is not None
                and e.response.status_code == 400
                and "can't be found" in e.response.text.lower()
            ):
                pass
            else:
                raise RuntimeError(f"Failed to delete UCS backup: {e}")

    # ==============================================================
    # High Availability
    # ==============================================================

    #def get_failover_status(self):
    #    """
    #    Retrieve device high-availability information.

    #    Information includes:
    #        - Whether failover is configured
    #        - Current device failover state
    #    """
    #    raise NotImplementedError

    # ==============================================================
    # Certificate Management
    # ==============================================================

    def get_certificates(self):
        """
        Retrieve certificate metadata across accessible partitions.

        Information includes:
            - Certificate name and full path
            - Issuer
            - Expiration
            - Serial number
            - Key size
            - Subject country
            - Subject state
            - Subject locality
            - Subject organization
            - Subject organizational unit
            - Subject common name
        """

        file_certs = self._get("/mgmt/tm/sys/file/ssl-cert").json()["items"]
        crypto_certs = self._get("/mgmt/tm/sys/crypto/cert").json()["items"]

        crypto_lookup = {
            cert["fullPath"]: cert for cert in crypto_certs
        }

        for cert in file_certs:
            crypto = crypto_lookup.get(cert["fullPath"], {})

            cert.update({
                "country": crypto.get("country", ""),
                "state": crypto.get("state", ""),
                "city": crypto.get("city", ""),
                "organization": crypto.get("organization", ""),
                "ou": crypto.get("ou", ""),
                "commonName": crypto.get("commonName", ""),
                "emailAddress": crypto.get("emailAddress", "")
            })

        return file_certs

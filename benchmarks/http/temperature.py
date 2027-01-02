# SPDX-License-Identifier: GPL-2.0-or-later
"""Only record timestamps, battery temperature and charging status."""
import asyncio
from pathlib import Path
import time
from pymobiledevice3.lockdown import create_using_usbmux
from pymobiledevice3.services.diagnostics import DiagnosticsService


async def watch():
    pin = (Path.home() / "Library/Application Support/iPhone11Server/device").read_text().strip()
    if not pin:
        raise ValueError("Missing iPhone 11 pin")
    async with await create_using_usbmux(serial=pin, connection_type="USB", autopair=False) as client:
        if client.product_type != "iPhone12,1":
            raise ValueError("Expected iPhone 11")
        async with DiagnosticsService(client) as service:
            while True:
                sample = await service.get_battery_info()
                print(time.time(), sample.temperature, sample.is_charging, flush=True)
                await asyncio.sleep(2)


if __name__ == "__main__":
    asyncio.run(watch())

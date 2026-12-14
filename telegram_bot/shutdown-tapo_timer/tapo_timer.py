import asyncio
import os
import sys

from plugp100.common.credentials import AuthCredential
from plugp100.new.device_factory import connect, DeviceConnectConfiguration
from plugp100.new.components.countdown import Countdown


async def main():
    if len(sys.argv) != 3 or sys.argv[1] != "off":
        print("Usage: tapo_timer.py off <seconds>", file=sys.stderr)
        return 2

    try:
        timer_seconds = int(sys.argv[2])
    except ValueError:
        print("Timer duration must be an integer.", file=sys.stderr)
        return 2
    if not 1 <= timer_seconds <= 604800:
        print("Timer duration must be between 1 and 604800 seconds.", file=sys.stderr)
        return 2

    email = os.environ.get("TAPO_EMAIL")
    password = os.environ.get("TAPO_PASSWORD")
    host = os.environ.get("TAPO_HOST")
    if not email or not password or not host:
        print("TAPO_EMAIL, TAPO_PASSWORD, and TAPO_HOST must be set.", file=sys.stderr)
        return 2

    device = None
    try:
        credentials = AuthCredential(email, password)
        device_config = DeviceConnectConfiguration(
            host=host,
            credentials=credentials,
        )
        device = await connect(device_config)
        await device.update()

        countdown = device.get_component(Countdown)
        if countdown is None:
            print("This device does not support countdown timers.", file=sys.stderr)
            return 1

        result = await countdown.add_countdown_off(timer_seconds)
        if result.is_success():
            print("Hardware countdown timer set successfully.")
            return 0
        print(f"Could not set countdown timer: {result}", file=sys.stderr)
        return 1
    except Exception as error:
        print(f"Tapo operation failed: {error}", file=sys.stderr)
        return 1
    finally:
        if device is not None:
            await device.client.close()

if __name__ == "__main__":
    sys.exit(asyncio.run(main()))
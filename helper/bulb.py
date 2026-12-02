import asyncio
import ipaddress
import json
import logging
import sys

from kasa import Discover, Module
from kasa.exceptions import AuthenticationError, TimeoutError as KasaTimeoutError
from kasa.exceptions import UnsupportedDeviceError, UnsupportedEncryptionError


DISCOVERY_TIMEOUT = 4
QUERY_TIMEOUT = 5
REQUEST_TIMEOUT = 20
MAX_INPUT = 16384
ACTIONS = {"discover", "state", "power", "brightness", "temperature", "color", "preset"}
LOCAL_NETWORKS = tuple(ipaddress.ip_network(value) for value in (
    "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "127.0.0.0/8",
    "169.254.0.0/16", "fc00::/7", "fe80::/10", "::1/128",
))


class RequestError(Exception):
    pass


class UnsupportedError(Exception):
    pass


def bounded_int(value, minimum, maximum):
    return type(value) is int and minimum <= value <= maximum


def validate(request):
    if type(request) is not dict:
        raise RequestError
    action = request.get("action")
    if type(action) is not str or action not in ACTIONS:
        raise RequestError
    allowed = {"action", "username", "password", "host"}
    if action in {"power", "brightness", "temperature"}:
        allowed.add("value")
    if action == "color":
        allowed.update(("hue", "saturation"))
    if action == "preset":
        allowed.update(("isOn", "brightness", "temperature", "hue", "saturation"))
    if request.keys() - allowed:
        raise RequestError
    if "username" in request or "password" in request:
        if any(type(request.get(key)) is not str or not request[key]
               or len(request[key]) > 1024 for key in ("username", "password")):
            raise RequestError
    if "host" in request:
        host = request["host"]
        if type(host) is not str or "%" in host:
            raise RequestError
        try:
            address = ipaddress.ip_address(host)
        except ValueError:
            raise RequestError from None
        if not any(address in network for network in LOCAL_NETWORKS):
            raise RequestError
    elif action != "discover":
        raise RequestError
    if action == "power" and type(request.get("value")) is not bool:
        raise RequestError
    if action == "brightness" and not bounded_int(request.get("value"), 0, 100):
        raise RequestError
    if action == "temperature" and not bounded_int(request.get("value"), 1000, 10000):
        raise RequestError
    if action == "color" and not (
        bounded_int(request.get("hue"), 0, 360)
        and bounded_int(request.get("saturation"), 0, 100)
    ):
        raise RequestError
    if action == "preset":
        if type(request.get("isOn")) is not bool:
            raise RequestError
        for key, minimum, maximum in (
            ("brightness", 1, 100), ("temperature", 1000, 10000),
            ("hue", 0, 360), ("saturation", 0, 100),
        ):
            if key in request and not bounded_int(request[key], minimum, maximum):
                raise RequestError
        if ("hue" in request) != ("saturation" in request):
            raise RequestError
        if "temperature" in request and "hue" in request:
            raise RequestError
    return request


def light_for(device):
    light = device.modules.get(Module.Light)
    if light is None:
        raise UnsupportedError
    return light


def temperature_range(device, light):
    feature = device.features.get("color_temperature")
    if feature is None:
        feature = light.get_feature("color_temp")
    if feature is None or feature.range is None:
        return None, None
    return feature.range


def snapshot(device):
    light = light_for(device)
    temperature = light.has_feature("color_temp")
    minimum, maximum = temperature_range(device, light) if temperature else (None, None)
    hsv = light.hsv if light.has_feature("hsv") else None
    return {
        "host": device.host,
        "alias": device.alias,
        "model": device.model,
        "isOn": device.is_on,
        "brightness": light.brightness if light.has_feature("brightness") else None,
        "temperature": light.color_temp if temperature else None,
        "hue": hsv[0] if hsv is not None else None,
        "saturation": hsv[1] if hsv is not None else None,
        "minTemperature": minimum,
        "maxTemperature": maximum,
    }


async def operate(request, devices):
    options = {"discovery_timeout": DISCOVERY_TIMEOUT, "timeout": QUERY_TIMEOUT}
    options.update({key: request[key] for key in ("username", "password") if key in request})
    if "host" in request:
        device = await Discover.discover_single(request["host"], **options)
        if device is None:
            raise UnsupportedError
        devices.append(device)
    else:
        async def remember(device):
            if all(device is not known for known in devices):
                devices.append(device)

        found = await Discover.discover(on_discovered=remember, **options)
        for device in found.values():
            await remember(device)
    if request["action"] == "discover":
        async def inspect(device):
            await asyncio.wait_for(device.update(), QUERY_TIMEOUT)
            if Module.Light in device.modules:
                return snapshot(device)
            return None

        results = await asyncio.gather(
            *(inspect(device) for device in devices), return_exceptions=True
        )
        healthy = [item for item in results if item is not None and not isinstance(item, BaseException)]
        if not healthy:
            for result in results:
                if isinstance(result, BaseException):
                    raise result
        return {"ok": True, "devices": sorted(healthy, key=lambda item: item["host"])}
    device = devices[0]
    await device.update()
    light = light_for(device)
    action = request["action"]
    if action == "preset":
        for key, feature in (("brightness", "brightness"), ("temperature", "color_temp"),
                             ("hue", "hsv")):
            if key in request and not light.has_feature(feature):
                raise UnsupportedError
        if "temperature" in request:
            minimum, maximum = temperature_range(device, light)
            if minimum is None or maximum is None:
                raise UnsupportedError
            if not minimum <= request["temperature"] <= maximum:
                raise RequestError
        if "temperature" in request:
            options = {"brightness": request["brightness"]} if "brightness" in request else {}
            await light.set_color_temp(request["temperature"], **options)
        elif "hue" in request:
            options = {"value": request["brightness"]} if "brightness" in request else {}
            await light.set_hsv(request["hue"], request["saturation"], **options)
        elif "brightness" in request:
            await light.set_brightness(request["brightness"])
        await (device.turn_on() if request["isOn"] else device.turn_off())
    elif action == "power":
        await (device.turn_on() if request["value"] else device.turn_off())
    elif action in {"brightness", "temperature", "color"}:
        feature = {"brightness": "brightness", "temperature": "color_temp", "color": "hsv"}[action]
        if not light.has_feature(feature):
            raise UnsupportedError
        if action == "brightness":
            await light.set_brightness(request["value"])
        elif action == "temperature":
            minimum, maximum = temperature_range(device, light)
            if minimum is None or maximum is None:
                raise UnsupportedError
            if not minimum <= request["value"] <= maximum:
                raise RequestError
            await light.set_color_temp(request["value"])
        else:
            await light.set_hsv(request["hue"], request["saturation"])
    if action != "state":
        await device.update()
    return {"ok": True, "device": snapshot(device)}


async def handle_request(request):
    devices = []
    try:
        validate(request)
        return await asyncio.wait_for(operate(request, devices), REQUEST_TIMEOUT)
    except RequestError:
        return {"ok": False, "error": "Invalid request. Check the action, local IP address, and values."}
    except AuthenticationError:
        return {"ok": False, "error": "Authentication failed. Check your TP-Link credentials."}
    except (TimeoutError, KasaTimeoutError):
        return {"ok": False, "error": "Device timed out. Check its address and Wi-Fi connection."}
    except (UnsupportedError, UnsupportedDeviceError, UnsupportedEncryptionError):
        return {"ok": False, "error": "This device or light feature is not supported."}
    except Exception:
        return {"ok": False, "error": "Unable to communicate with the device. Check its address and connection."}
    finally:
        async def close(device):
            try:
                await asyncio.wait_for(device.protocol.close(), QUERY_TIMEOUT)
            except Exception:
                pass

        await asyncio.gather(*(close(device) for device in devices))


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise RequestError
        result[key] = value
    return result


def main():
    logging.disable(logging.CRITICAL)
    try:
        raw = sys.stdin.buffer.read(MAX_INPUT + 1)
        if len(raw) > MAX_INPUT:
            raise RequestError
        request = json.loads(raw, object_pairs_hook=unique_object)
    except (ValueError, UnicodeError, RequestError, RecursionError):
        response = {"ok": False, "error": "Invalid JSON request."}
    else:
        response = asyncio.run(handle_request(request))
    sys.stdout.write(json.dumps(response, allow_nan=False) + "\n")


if __name__ == "__main__":
    main()

import asyncio
import json
from pathlib import Path
import subprocess
import sys
import unittest
from unittest.mock import AsyncMock, Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import bulb
from kasa import Module
from kasa.exceptions import AuthenticationError, KasaException, UnsupportedDeviceError


def make_device(host="192.168.1.10", supported=("brightness", "color_temp", "hsv")):
    light = Mock()
    light.has_feature.side_effect = lambda name: name in supported
    light.brightness = 42
    light.color_temp = 3000
    light.hsv = (120, 80, 42)
    light.set_brightness = AsyncMock()
    light.set_color_temp = AsyncMock()
    light.set_hsv = AsyncMock()
    feature = Mock()
    feature.range = (2500, 6500)
    light.get_feature.return_value = feature
    device = Mock()
    device.host = host
    device.alias = "Desk"
    device.model = "L530"
    device.is_on = True
    device.modules = {Module.Light: light}
    device.features = {"color_temperature": feature}
    device.update = AsyncMock()
    device.turn_on = AsyncMock()
    device.turn_off = AsyncMock()
    device.protocol.close = AsyncMock()
    return device


class HelperTests(unittest.IsolatedAsyncioTestCase):
    async def single(self, request, device=None):
        device = device or make_device()
        with patch.object(bulb.Discover, "discover_single", AsyncMock(return_value=device)) as discover:
            result = await bulb.handle_request({"host": device.host, **request})
        return result, device, discover

    async def test_state_schema_and_credentials(self):
        result, device, discover = await self.single({
            "action": "state", "username": "email", "password": "secret"
        })
        self.assertEqual(result, {"ok": True, "device": {
            "host": device.host, "alias": "Desk", "model": "L530", "isOn": True,
            "brightness": 42, "temperature": 3000, "hue": 120, "saturation": 80,
            "minTemperature": 2500, "maxTemperature": 6500,
        }})
        self.assertEqual(discover.call_args.kwargs["password"], "secret")
        device.update.assert_awaited_once()
        device.protocol.close.assert_awaited_once()

    async def test_controls(self):
        cases = [
            ({"action": "power", "value": True}, "turn_on", ()),
            ({"action": "power", "value": False}, "turn_off", ()),
            ({"action": "brightness", "value": 0}, "set_brightness", (0,)),
            ({"action": "temperature", "value": 5000}, "set_color_temp", (5000,)),
            ({"action": "color", "hue": 360, "saturation": 100}, "set_hsv", (360, 100)),
        ]
        for request, method, arguments in cases:
            with self.subTest(request=request):
                result, device, _ = await self.single(request)
                self.assertTrue(result["ok"])
                target = device if method.startswith("turn_") else device.modules[Module.Light]
                getattr(target, method).assert_awaited_once_with(*arguments)
                self.assertEqual(device.update.await_count, 2)
                device.protocol.close.assert_awaited_once()

    async def test_presets_restore_settings_then_power_and_snapshot(self):
        cases = [
            ({"temperature": 2500, "brightness": 1}, "set_color_temp", (2500,), {"brightness": 1}),
            ({"temperature": 6500}, "set_color_temp", (6500,), {}),
            ({"hue": 360, "saturation": 100, "brightness": 100}, "set_hsv", (360, 100), {"value": 100}),
            ({"hue": 0, "saturation": 0}, "set_hsv", (0, 0), {}),
            ({"brightness": 42}, "set_brightness", (42,), {}),
            ({}, None, (), {}),
        ]
        for settings, method, args, kwargs in cases:
            for is_on in (True, False):
                with self.subTest(settings=settings, is_on=is_on):
                    device = make_device()
                    light = device.modules[Module.Light]
                    events = []
                    device.update.side_effect = lambda: events.append("update")
                    if method:
                        getattr(light, method).side_effect = lambda *a, **k: events.append("settings")
                    def restore_power():
                        events.append("power")
                        device.is_on = is_on
                    power = device.turn_on if is_on else device.turn_off
                    power.side_effect = restore_power
                    result, _, discover = await self.single({
                        "action": "preset", "isOn": is_on, "username": "email",
                        "password": "secret", **settings,
                    }, device)
                    self.assertTrue(result["ok"])
                    self.assertEqual(result["device"]["isOn"], is_on)
                    self.assertEqual(events, ["update"] + (["settings"] if method else []) + ["power", "update"])
                    for name in ("set_color_temp", "set_hsv", "set_brightness"):
                        target = getattr(light, name)
                        if name == method:
                            target.assert_awaited_once_with(*args, **kwargs)
                        else:
                            target.assert_not_awaited()
                    power.assert_awaited_once_with()
                    (device.turn_off if is_on else device.turn_on).assert_not_awaited()
                    self.assertEqual(discover.call_args.kwargs["username"], "email")
                    device.protocol.close.assert_awaited_once()

    async def test_preset_invalid_shapes_prevent_network(self):
        invalid = [{}, {"isOn": None}, {"isOn": 1}, {"isOn": "false"},
                   {"isOn": False, "value": 42}, {"isOn": False, "extra": 1},
                   {"isOn": False, "hue": 1}, {"isOn": False, "saturation": 1},
                   {"isOn": False, "temperature": 3000, "hue": 1, "saturation": 1}]
        for key, minimum, maximum in (("brightness", 1, 100), ("temperature", 1000, 10000),
                                      ("hue", 0, 360), ("saturation", 0, 100)):
            for value in (minimum - 1, maximum + 1, True, None, "42", 42.0):
                settings = {"isOn": False}
                if key in ("hue", "saturation"):
                    settings.update(hue=1, saturation=1)
                invalid.append({**settings, key: value})
        with patch.object(bulb.Discover, "discover_single", AsyncMock()) as discover:
            for settings in invalid:
                with self.subTest(settings=settings):
                    result = await bulb.handle_request({
                        "action": "preset", "host": "192.168.1.10", **settings,
                    })
                    self.assertIn("Invalid request", result["error"])
            discover.assert_not_awaited()

    async def test_preset_preflight_prevents_all_mutations(self):
        cases = [
            (("color_temp", "hsv"), {"brightness": 42, "temperature": 3000}, "not supported"),
            (("brightness", "hsv"), {"brightness": 42, "temperature": 3000}, "not supported"),
            (("brightness", "color_temp"), {"brightness": 42, "hue": 1, "saturation": 1}, "not supported"),
            (("brightness", "color_temp", "hsv"), {"temperature": 2499}, "Invalid request"),
            (("brightness", "color_temp", "hsv"), {"temperature": 6501}, "Invalid request"),
        ]
        for supported, settings, error in cases:
            for is_on in (True, False):
                with self.subTest(supported=supported, settings=settings, is_on=is_on):
                    device = make_device(supported=supported)
                    result, _, _ = await self.single({"action": "preset", "isOn": is_on, **settings}, device)
                    self.assertIn(error, result["error"])
                    self.assert_no_preset_mutations(device)
        for bounds in (None, (None, None)):
            device = make_device()
            device.features["color_temperature"].range = bounds
            result, _, _ = await self.single({"action": "preset", "isOn": False, "temperature": 3000}, device)
            self.assertIn("not supported", result["error"])
            self.assert_no_preset_mutations(device)

    def assert_no_preset_mutations(self, device):
        device.turn_on.assert_not_awaited()
        device.turn_off.assert_not_awaited()
        for method in ("set_color_temp", "set_hsv", "set_brightness"):
            getattr(device.modules[Module.Light], method).assert_not_awaited()
        device.update.assert_awaited_once()
        device.protocol.close.assert_awaited_once()

    async def test_preset_setting_failure_is_sanitized_and_closed(self):
        device = make_device()
        device.modules[Module.Light].set_brightness.side_effect = KasaException("secret")
        result, _, _ = await self.single({"action": "preset", "isOn": False, "brightness": 42}, device)
        self.assertIn("Unable", result["error"])
        self.assertNotIn("secret", json.dumps(result))
        device.turn_on.assert_not_awaited()
        device.turn_off.assert_not_awaited()
        device.protocol.close.assert_awaited_once()

    async def test_discovery_filters_and_closes_all(self):
        first = make_device()
        second = make_device("192.168.1.11")
        second.modules = {}
        async def discover(**options):
            await options["on_discovered"](first)
            return {first.host: first, second.host: second}
        with patch.object(bulb.Discover, "discover", discover):
            result = await bulb.handle_request({"action": "discover"})
        self.assertTrue(result["ok"])
        self.assertEqual(len(result["devices"]), 1)
        for device in (first, second):
            device.protocol.close.assert_awaited_once()

    async def test_manual_discovery(self):
        result, device, discover = await self.single({"action": "discover"})
        self.assertEqual(result["devices"][0]["host"], device.host)
        discover.assert_awaited_once()
        device.protocol.close.assert_awaited_once()

    async def test_unsupported_features_are_null(self):
        device = make_device(supported=())
        result, _, _ = await self.single({"action": "state"}, device)
        for key in ("brightness", "temperature", "hue", "saturation", "minTemperature", "maxTemperature"):
            self.assertIsNone(result["device"][key])
        result, _, _ = await self.single({"action": "color", "hue": 1, "saturation": 1}, device)
        self.assertFalse(result["ok"])
        self.assertIn("not supported", result["error"])
        device.modules[Module.Light].set_hsv.assert_not_awaited()

    async def test_temperature_range_and_fallback(self):
        device = make_device()
        device.features = {}
        result, _, _ = await self.single({"action": "temperature", "value": 2000}, device)
        self.assertFalse(result["ok"])
        device.modules[Module.Light].set_color_temp.assert_not_awaited()
        result, _, _ = await self.single({"action": "state"}, device)
        self.assertEqual(result["device"]["maxTemperature"], 6500)

    async def test_failures_are_sanitized_and_closed(self):
        for exception, text in (
            (AuthenticationError("secret"), "Authentication"),
            (TimeoutError("secret"), "timed out"),
            (UnsupportedDeviceError("secret"), "not supported"),
            (KasaException("secret"), "Unable"),
        ):
            with self.subTest(exception=type(exception)):
                device = make_device()
                device.update.side_effect = exception
                result, _, _ = await self.single({"action": "state"}, device)
                self.assertFalse(result["ok"])
                self.assertIn(text, result["error"])
                self.assertNotIn("secret", json.dumps(result))
                device.protocol.close.assert_awaited_once()

    async def test_discovery_error_closes_callback_devices(self):
        device = make_device()
        async def discover(**options):
            await options["on_discovered"](device)
            raise RuntimeError("secret")
        with patch.object(bulb.Discover, "discover", discover):
            result = await bulb.handle_request({"action": "discover"})
        self.assertFalse(result["ok"])
        device.protocol.close.assert_awaited_once()

    async def test_discovery_update_failure_closes_every_device(self):
        first, second = make_device(), make_device("192.168.1.11")
        first.update.side_effect = AuthenticationError("secret")
        second.update.side_effect = KasaException("secret")
        with patch.object(bulb.Discover, "discover", AsyncMock(return_value={"a": first, "b": second})):
            result = await bulb.handle_request({"action": "discover"})
        self.assertFalse(result["ok"])
        self.assertIn("Authentication", result["error"])
        self.assertNotIn("secret", json.dumps(result))
        for device in (first, second):
            device.protocol.close.assert_awaited_once()

    async def test_discovery_returns_healthy_bulbs_despite_update_failure(self):
        for exception in (AuthenticationError("secret"), KasaException("secret")):
            with self.subTest(exception=type(exception)):
                failed = make_device()
                healthy = make_device("192.168.1.11")
                failed.update.side_effect = exception
                with patch.object(bulb.Discover, "discover", AsyncMock(
                    return_value={"a": failed, "b": healthy}
                )):
                    result = await bulb.handle_request({"action": "discover"})
                self.assertEqual(result, {"ok": True, "devices": [bulb.snapshot(healthy)]})
                for device in (failed, healthy):
                    device.update.assert_awaited_once()
                    device.protocol.close.assert_awaited_once()

    async def test_operation_timeout_and_close_failure(self):
        device = make_device()
        async def slow():
            await asyncio.sleep(1)
        device.update.side_effect = slow
        device.protocol.close.side_effect = RuntimeError("secret")
        with patch.object(bulb, "REQUEST_TIMEOUT", 0.01):
            result, _, _ = await self.single({"action": "state"}, device)
        self.assertIn("timed out", result["error"])
        device.protocol.close.assert_awaited_once()

    async def test_validation_prevents_network(self):
        invalid = [None, [], {}, {"action": []}, {"action": "exec"},
                   {"action": "state"}, {"action": "discover", "extra": 1},
                   {"action": "discover", "username": "name"},
                   {"action": "discover", "username": "", "password": "p"}]
        for host in ("example.com", "8.8.8.8", "0.0.0.0", "224.0.0.1", "255.255.255.255", "192.0.2.1", "fe80::1%en0", 123, None):
            invalid.append({"action": "state", "host": host})
        for action, value in (("power", 1), ("brightness", True), ("brightness", -1),
                              ("brightness", 101), ("temperature", 999), ("temperature", 10001)):
            invalid.append({"action": action, "host": "192.168.1.1", "value": value})
        invalid.extend([
            {"action": "color", "host": "192.168.1.1", "hue": 361, "saturation": 1},
            {"action": "color", "host": "192.168.1.1", "hue": 1, "saturation": False},
        ])
        with patch.object(bulb.Discover, "discover", AsyncMock()) as broadcast, patch.object(
            bulb.Discover, "discover_single", AsyncMock()
        ) as single:
            for request in invalid:
                with self.subTest(request=request):
                    self.assertFalse((await bulb.handle_request(request))["ok"])
            broadcast.assert_not_awaited()
            single.assert_not_awaited()

    def test_local_ip_validation(self):
        for host in ("192.168.1.1", "10.0.0.1", "172.16.0.1", "127.0.0.1", "169.254.1.1", "::1", "fd00::1", "fe80::1"):
            bulb.validate({"action": "state", "host": host})


class ProcessTests(unittest.TestCase):
    def test_malformed_json_subprocess(self):
        for raw in (b"{", b"", b"\xff", b'{"action":"discover","action":"state"}',
                    b"[]", b"{} {}", b"x" * (bulb.MAX_INPUT + 1)):
            with self.subTest(raw=raw[:40]):
                process = subprocess.run(
                    [sys.executable, str(Path(bulb.__file__))], input=raw,
                    stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=5,
                )
                self.assertEqual(process.returncode, 0)
                self.assertEqual(process.stderr, b"")
                self.assertEqual(len(process.stdout.splitlines()), 1)
                self.assertFalse(json.loads(process.stdout)["ok"])


if __name__ == "__main__":
    unittest.main()

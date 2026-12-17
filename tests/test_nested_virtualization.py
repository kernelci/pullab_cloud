"""Unit tests for nested virtualization support in launch_vm."""
# pylint: disable=protected-access

__authors__ = ["Norbert Manthey <nmanthey@amazon.de>"]
__copyright__ = "Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved."
# SPDX-License-Identifier: Apache-2.0

from unittest.mock import MagicMock, patch

import pytest

from kernel_ci_cloud_labs import launch_vm
from kernel_ci_cloud_labs.launch_vm import VMLauncher


def _instance_types_response(instance_type, features):
    """Build a DescribeInstanceTypes response for one instance type."""
    processor_info = {"SupportedArchitectures": ["x86_64"]}
    if features is not None:
        processor_info["SupportedFeatures"] = features
    return {"InstanceTypes": [{"InstanceType": instance_type, "ProcessorInfo": processor_info}]}


@pytest.fixture(autouse=True)
def _empty_feature_cache():
    """Start every test with an empty per-process instance type cache."""
    launch_vm._INSTANCE_TYPE_FEATURES.clear()
    yield
    launch_vm._INSTANCE_TYPE_FEATURES.clear()


@pytest.fixture
def _mock_boto3():
    """Patch boto3 so VMLauncher.__init__ doesn't need real AWS credentials."""
    with patch("kernel_ci_cloud_labs.launch_vm.boto3") as mock_boto:
        mock_boto.client.return_value = MagicMock()
        yield mock_boto


def _make_launcher(instance_type):
    """Create a VMLauncher with a given instance_type, mocking AWS."""
    vm_config = {
        "instance_type": instance_type,
        "ami_id": "ami-test123",
        "role_name": "test-role",
        "s3_bucket": "test-bucket",
        "run_prefix": "run_test",
    }
    return VMLauncher(vm_config)


@pytest.mark.usefixtures("_mock_boto3")
class TestNestedVirtualization:
    """Tests for _supports_nested_virtualization and CpuOptions."""

    def test_reported_feature_enables_nested(self):
        launcher = _make_launcher("c8i.4xlarge")
        launcher.ec2.describe_instance_types.return_value = _instance_types_response(
            "c8i.4xlarge", ["nested-virtualization", "metal-compatibility"]
        )
        assert launcher._supports_nested_virtualization() is True
        launcher.ec2.describe_instance_types.assert_called_once_with(InstanceTypes=["c8i.4xlarge"])

    def test_other_features_only_do_not_enable_nested(self):
        launcher = _make_launcher("c7a.4xlarge")
        launcher.ec2.describe_instance_types.return_value = _instance_types_response(
            "c7a.4xlarge", ["amd-sev-snp"]
        )
        assert launcher._supports_nested_virtualization() is False

    def test_missing_feature_list_does_not_enable_nested(self):
        launcher = _make_launcher("c8g.4xlarge")
        launcher.ec2.describe_instance_types.return_value = _instance_types_response("c8g.4xlarge", None)
        assert launcher._supports_nested_virtualization() is False

    def test_lookup_error_does_not_enable_nested(self):
        launcher = _make_launcher("c8i.4xlarge")
        launcher.ec2.describe_instance_types.side_effect = RuntimeError("AccessDenied")
        assert launcher._supports_nested_virtualization() is False

    @pytest.mark.parametrize(
        "features, expected",
        [(["nested-virtualization"], {"NestedVirtualization": "enabled"}), ([], None)],
    )
    def test_spawn_vm_sets_cpu_options_only_when_supported(self, features, expected):
        launcher = _make_launcher("c8i.4xlarge")
        launcher.ec2.describe_instance_types.return_value = _instance_types_response("c8i.4xlarge", features)
        launcher.ec2.run_instances.return_value = {"Instances": [{"InstanceId": "i-0123456789abcdef0"}]}

        assert launcher.spawn_vm() == "i-0123456789abcdef0"

        params = launcher.ec2.run_instances.call_args.kwargs
        assert params.get("CpuOptions") == expected

    def test_lookup_runs_once_per_instance_type(self):
        first = _make_launcher("c8i.4xlarge")
        second = _make_launcher("c8i.4xlarge")
        first.ec2.describe_instance_types.return_value = _instance_types_response(
            "c8i.4xlarge", ["nested-virtualization"]
        )

        assert first._supports_nested_virtualization() is True
        assert second._supports_nested_virtualization() is True
        # Both launchers share the mocked client, so one call means the
        # second answer came from the cache.
        first.ec2.describe_instance_types.assert_called_once_with(InstanceTypes=["c8i.4xlarge"])

    def test_failed_lookup_is_retried(self):
        launcher = _make_launcher("c8i.4xlarge")
        launcher.ec2.describe_instance_types.side_effect = [
            RuntimeError("Throttling"),
            _instance_types_response("c8i.4xlarge", ["nested-virtualization"]),
        ]

        assert launcher._supports_nested_virtualization() is False
        assert launcher._supports_nested_virtualization() is True
        assert launcher.ec2.describe_instance_types.call_count == 2

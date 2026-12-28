load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//py/tests:analysis_failure_test.bzl", "analysis_failure_test")
load("//uv/private/extension:dep_groups.bzl", "resolve_dependency_group_specs")

def _flat_group_test_impl(ctx):
    env = unittest.begin(ctx)
    groups = {"dev": ["pytest", "ruff==0.1.0"]}
    asserts.equals(env, ["pytest", "ruff==0.1.0"], resolve_dependency_group_specs(groups, "dev"))
    asserts.equals(env, [], resolve_dependency_group_specs({"empty": []}, "empty"))
    return unittest.end(env)

flat_group_test = unittest.make(_flat_group_test_impl)

def _include_group_test_impl(ctx):
    env = unittest.begin(ctx)

    # Includes expand in place, preserving spec order.
    groups = {
        "lint": ["ruff"],
        "dev": ["pytest", {"include-group": "lint"}, "mypy"],
    }
    asserts.equals(
        env,
        ["pytest", "ruff", "mypy"],
        resolve_dependency_group_specs(groups, "dev"),
    )
    return unittest.end(env)

include_group_test = unittest.make(_include_group_test_impl)

def _nested_include_test_impl(ctx):
    env = unittest.begin(ctx)
    groups = {
        "leaf": ["a", "b"],
        "mid": [{"include-group": "leaf"}, "c"],
        "top": ["d", {"include-group": "mid"}],
    }
    asserts.equals(
        env,
        ["d", "a", "b", "c"],
        resolve_dependency_group_specs(groups, "top"),
    )
    return unittest.end(env)

nested_include_test = unittest.make(_nested_include_test_impl)

def _repeated_include_test_impl(ctx):
    env = unittest.begin(ctx)
    groups = {
        "tests": ["pytest"],
        "ty": ["ty", {"include-group": "tests"}],
        "dev": [{"include-group": "tests"}, {"include-group": "ty"}],
    }
    asserts.equals(env, ["pytest", "ty", "pytest"], resolve_dependency_group_specs(groups, "dev"))
    return unittest.end(env)

repeated_include_test = unittest.make(_repeated_include_test_impl)

def _circular_include_impl(_ctx):
    groups = {
        "dev": ["pytest", {"include-group": "lint"}],
        "lint": [{"include-group": "dev"}],
    }
    resolve_dependency_group_specs(groups, "dev")

_circular_include = rule(implementation = _circular_include_impl)

def dep_groups_test_suite():
    unittest.suite(
        "dep_groups_tests",
        flat_group_test,
        include_group_test,
        nested_include_test,
        repeated_include_test,
    )

    _circular_include(
        name = "circular_include",
        tags = ["manual"],
    )

    analysis_failure_test(
        name = "circular_include_test",
        expected_error = "Circular dependency-group reference detected: 'lint' includes 'dev'",
        target_under_test = ":circular_include",
    )

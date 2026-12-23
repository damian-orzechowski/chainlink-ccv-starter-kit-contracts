// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {PauseLane} from "../../script/configure/PauseLane.s.sol";
import {BaseScript} from "../../src/lib/BaseScript.sol";
import {Types} from "../../src/lib/Types.sol";
import {CommitteeVerifierSetup} from "./CommitteeVerifierSetup.t.sol";
import {CommitteeVerifier} from "@chainlink/contracts-ccip/contracts/ccvs/CommitteeVerifier.sol";
import {VersionedVerifierResolver} from "@chainlink/contracts-ccip/contracts/ccvs/VersionedVerifierResolver.sol";
import {BaseVerifier} from "@chainlink/contracts-ccip/contracts/ccvs/components/BaseVerifier.sol";
import {IRouter} from "@chainlink/contracts-ccip/contracts/interfaces/IRouter.sol";

/// @dev Drives run()'s body in SAFE mode with in-memory config: the env and `config/` are
///      process-global, so going through them would make the test order-sensitive.
contract PauseLaneHarness is PauseLane {
  function runSafe(
    string calldata outputAlias,
    string calldata laneName,
    string calldata lanePath,
    Types.LaneConfig memory lane,
    Types.Deployment memory deployment,
    address safe,
    Target target
  ) external {
    _initOutput(OutputMode.SAFE, outputAlias, safe);
    _run(laneName, lanePath, lane, deployment, target);
  }
}

/// @notice Exercises the PauseLane builders against the real CommitteeVerifier (deployed by
///         the fixture, owned by this test) and the lane-file write against a scratch copy.
contract PauseLaneTest is CommitteeVerifierSetup {
  PauseLane internal script;

  uint64 internal constant DEST = 3478487238524512106;
  address internal constant ROUTER = address(0x0BF3dE8c5D3e8A2B34D2BEeB17ABfCeBaf363A59);
  string internal constant EXAMPLE_LANE = "config/operator/lanes/sepolia-to-base_sepolia.example.json";

  function setUp() public override {
    super.setUp();
    script = new PauseLane();
  }

  /// @dev Configures DEST on the verifier the way apply-remote-config would.
  function _configureDest(
    address router
  ) internal {
    BaseVerifier.RemoteChainConfigArgs[] memory args = new BaseVerifier.RemoteChainConfigArgs[](1);
    args[0] = BaseVerifier.RemoteChainConfigArgs({
      router: IRouter(router),
      remoteChainSelector: DEST,
      allowlistEnabled: true,
      feeUSDCents: 50,
      gasForVerification: 200000,
      payloadSizeBytes: 32
    });
    verifier.applyRemoteChainConfigUpdates(args);
  }

  function _current() internal view returns (BaseVerifier.RemoteChainConfigArgs memory cfg) {
    // the other return values are deliberately ignored
    // forge-lint: disable-next-line(unused-return)
    (cfg,) = verifier.getRemoteChainConfig(DEST);
  }

  // ---------------------------------------------------------------------------
  //  isPaused
  // ---------------------------------------------------------------------------

  function test_isPaused_trueWhenNeverConfigured() public view {
    assertTrue(script.isPaused(address(verifier), DEST), "unconfigured destination already rejects outbound");
  }

  function test_isPaused_falseWhenRouterSet() public {
    _configureDest(ROUTER);
    assertFalse(script.isPaused(address(verifier), DEST));
  }

  function test_isPaused_trueWhenRouterZero() public {
    _configureDest(address(0));
    assertTrue(script.isPaused(address(verifier), DEST));
  }

  // ---------------------------------------------------------------------------
  //  argsFor / callFor: only the router changes
  // ---------------------------------------------------------------------------

  function test_argsFor_zeroesRouterOnly() public {
    _configureDest(ROUTER);
    BaseVerifier.RemoteChainConfigArgs memory args = script.argsFor(_current());

    assertEq(address(args.router), address(0), "router zeroed");
    assertEq(args.remoteChainSelector, DEST, "selector kept");
    assertEq(args.allowlistEnabled, true, "allowlistEnabled kept");
    assertEq(args.feeUSDCents, 50, "fee kept");
    assertEq(args.gasForVerification, 200000, "gas kept");
    assertEq(args.payloadSizeBytes, 32, "payload kept");
  }

  function test_argsFor_revertsWhenNeverConfigured() public {
    BaseVerifier.RemoteChainConfigArgs memory current = _current();
    vm.expectRevert(bytes("PauseLane: destination is not configured on this verifier"));
    // the call is expected to revert, so there is no return value to use
    // forge-lint: disable-next-line(unused-return)
    script.argsFor(current);
  }

  function test_callFor_pausesAndKeepsOtherFields() public {
    _configureDest(ROUTER);

    BaseScript.Call memory call = script.callFor(address(verifier), _current());
    assertEq(call.to, address(verifier), "target is verifier");
    (bool ok,) = call.to.call(call.data); // msg.sender == owner (this test)
    assertTrue(ok, "pause call applied");

    BaseVerifier.RemoteChainConfigArgs memory cfg = _current();
    assertEq(address(cfg.router), address(0), "paused");
    assertEq(cfg.allowlistEnabled, true, "allowlistEnabled untouched");
    assertEq(cfg.feeUSDCents, 50, "fee untouched");
    assertEq(cfg.gasForVerification, 200000, "gas untouched");
    assertEq(cfg.payloadSizeBytes, 32, "payload untouched");
    assertTrue(script.isPaused(address(verifier), DEST));
  }

  // ---------------------------------------------------------------------------
  //  recordPause: the lane file carries the pause
  // ---------------------------------------------------------------------------

  /// @dev One scratch file per test: tests run in parallel and must not share a path.
  ///      Parsed with raw JSON cheatcodes, not ConfigLib, so no operator catalog is needed.
  function _scratchLane(
    string memory name,
    string memory json
  ) internal returns (string memory path) {
    path = string.concat("out/governance/zz-scratch-pause-", name, ".json");
    vm.createDir("out/governance", true);
    vm.writeFile(path, json);
  }

  function test_recordPause_overwritesExplicitRouter() public {
    string memory path = _scratchLane("explicit", vm.readFile(EXAMPLE_LANE));
    vm.writeJson(vm.toString(ROUTER), path, ".remoteChainConfig.router");

    script.recordPause(path, ROUTER);

    string memory written = vm.readFile(path);
    assertEq(vm.parseJsonAddress(written, ".remoteChainConfig.router"), address(0), "router recorded as zero");
    assertEq(vm.parseJsonUint(written, ".remoteChainConfig.gasForVerification"), 200000, "other fields untouched");
    assertEq(vm.parseJsonString(written, ".name"), "sepolia-to-base_sepolia", "rest of the file untouched");
    vm.removeFile(path);
  }

  function test_recordPause_addsRouterKeyWhenInherited() public {
    // The example lane without its router key: the inherit path.
    string memory stripped = vm.replace(
      vm.readFile(EXAMPLE_LANE),
      "\"router\": \"0x0000000000000000000000000000000000000000\",\n    \"feeUSDCents\"",
      "\"feeUSDCents\""
    );
    assertFalse(vm.keyExistsJson(stripped, ".remoteChainConfig.router"), "setup: key removed");
    string memory path = _scratchLane("inherited", stripped);

    script.recordPause(path, ROUTER);

    string memory written = vm.readFile(path);
    assertTrue(vm.keyExistsJson(written, ".remoteChainConfig.router"), "key added");
    assertEq(vm.parseJsonAddress(written, ".remoteChainConfig.router"), address(0), "explicit zero");
    vm.removeFile(path);
  }

  function test_recordPause_leavesFileAloneWhenAlreadyZero() public {
    string memory path = _scratchLane("already-zero", vm.readFile(EXAMPLE_LANE));
    string memory before = vm.readFile(path);

    script.recordPause(path, address(0));

    assertEq(vm.readFile(path), before, "byte-identical");
    vm.removeFile(path);
  }

  // ---------------------------------------------------------------------------
  //  run: a run that stages nothing still clears the previous run's batch
  // ---------------------------------------------------------------------------

  function test_run_alreadyPaused_removesStaleBatch() public {
    string memory outputAlias = "test/pause-lane-already-paused";
    string memory laneName = "zz-scratch-already-paused";
    string memory batch = _plantStaleBatch(outputAlias, string.concat("pause-lane-", laneName));
    _configureDest(address(0));
    _routeDestTo(address(verifier));
    // The example lane records router 0x0, so recordPause leaves the scratch copy alone.
    string memory lanePath = _scratchLane("run-already-paused", vm.readFile(EXAMPLE_LANE));

    Types.LaneConfig memory lane;
    lane.name = laneName;
    lane.source.aliasName = "zz-scratch-src-chain";
    lane.dest.chainSelector = DEST;
    lane.versionTag = VERSION_TAG;

    new PauseLaneHarness()
      .runSafe(
        outputAlias,
        laneName,
        lanePath,
        lane,
        _fixtureDeployment(lane.source.aliasName),
        address(this),
        PauseLane.Target.ROUTED
      );

    assertFalse(vm.exists(batch), "stale batch removed rather than left importable");
    vm.removeFile(lanePath);
  }

  // ---------------------------------------------------------------------------
  //  run: the verifier paused is the one the resolver routes to
  // ---------------------------------------------------------------------------

  /// @dev Sets DEST's remote-chain config on `target`, the way apply-remote-config would.
  function _configureDestOn(
    CommitteeVerifier target,
    address router
  ) internal {
    BaseVerifier.RemoteChainConfigArgs[] memory args = new BaseVerifier.RemoteChainConfigArgs[](1);
    args[0] = BaseVerifier.RemoteChainConfigArgs({
      router: IRouter(router),
      remoteChainSelector: DEST,
      allowlistEnabled: true,
      feeUSDCents: 50,
      gasForVerification: 200000,
      payloadSizeBytes: 32
    });
    target.applyRemoteChainConfigUpdates(args);
  }

  /// @dev Routes DEST to `target` on the source resolver, as apply-outbound-implementations would.
  function _routeDestTo(
    address target
  ) internal {
    VersionedVerifierResolver.OutboundImplementationArgs[] memory args =
      new VersionedVerifierResolver.OutboundImplementationArgs[](1);
    args[0] = VersionedVerifierResolver.OutboundImplementationArgs({destChainSelector: DEST, verifier: target});
    resolver.applyOutboundImplementationUpdates(args);
  }

  /// @dev Mid-rotation state: both verifiers recorded, the lane already flipped to VERSION_TAG_V2.
  function _rotationDeployment() internal returns (Types.Deployment memory deployment) {
    _deploySecondVerifier();
    deployment = _fixtureDeployment("zz-scratch-src-chain");
    deployment.verifiers = new Types.VerifierDeployment[](2);
    deployment.verifiers[0] = _verifierRecord(VERSION_TAG, address(verifier));
    deployment.verifiers[1] = _verifierRecord(VERSION_TAG_V2, address(verifierV2));
  }

  /// @dev Runs PauseLane in SAFE mode on a scratch lane pinned to `tag` and returns the
  ///      batch path; the caller removes it.
  function _runPause(
    string memory name,
    bytes4 tag,
    Types.Deployment memory deployment
  ) internal returns (string memory batch) {
    return _runPauseAs(name, tag, deployment, address(this), PauseLane.Target.ROUTED);
  }

  /// @dev `_runPause` with the batch's Safe and the PAUSE_TARGET given. Returns the path of
  ///      the batch that target writes.
  function _runPauseAs(
    string memory name,
    bytes4 tag,
    Types.Deployment memory deployment,
    address safe,
    PauseLane.Target target
  ) internal returns (string memory batch) {
    string memory outputAlias = string.concat("test/pause-lane-", name);
    string memory laneName = string.concat("zz-scratch-", name);
    batch = string.concat(
      "out/safe/",
      outputAlias,
      "/pause-lane-",
      laneName,
      target == PauseLane.Target.DECLARED ? "-declared" : "",
      ".json"
    );
    // The example lane records router 0x0, so recordPause leaves the scratch copy alone.
    string memory lanePath = _scratchLane(name, vm.readFile(EXAMPLE_LANE));

    Types.LaneConfig memory lane;
    lane.name = laneName;
    lane.source.aliasName = deployment.aliasName;
    lane.dest.chainSelector = DEST;
    lane.versionTag = tag;

    PauseLaneHarness harness = new PauseLaneHarness();
    try harness.runSafe(outputAlias, laneName, lanePath, lane, deployment, safe, target) {
      vm.removeFile(lanePath);
    } catch (bytes memory reason) {
      vm.removeFile(lanePath);
      assembly ("memory-safe") {
        revert(add(reason, 0x20), mload(reason))
      }
    }
  }

  /// @dev Hands verifierV2 to `newOwner` (2-step), as a rotation that deployed it from
  ///      another key would leave it.
  function _giveV2To(
    address newOwner
  ) internal {
    verifierV2.transferOwnership(newOwner);
    vm.prank(newOwner);
    verifierV2.acceptOwnership();
  }

  /// @dev Asserts the batch holds exactly one pause call per entry of `targets`, in order,
  ///      and removes it.
  function _assertPausesOf(
    string memory batch,
    address[] memory targets
  ) internal {
    assertTrue(vm.exists(batch), "batch written");
    string memory json = vm.readFile(batch);
    for (uint256 i = 0; i < targets.length; ++i) {
      string memory key = string.concat(".transactions[", vm.toString(i), "].to");
      assertEq(vm.parseJsonAddress(json, key), targets[i], "pause target");
    }
    assertFalse(
      vm.keyExistsJson(json, string.concat(".transactions[", vm.toString(targets.length), "]")), "no extra call"
    );
    vm.removeFile(batch);
  }

  function _assertSinglePauseOf(
    string memory batch,
    address target
  ) internal {
    address[] memory targets = new address[](1);
    targets[0] = target;
    _assertPausesOf(batch, targets);
  }

  function test_run_rotation_pausesRoutedAndDeclared() public {
    Types.Deployment memory deployment = _rotationDeployment();
    _configureDestOn(verifier, ROUTER);
    _configureDestOn(verifierV2, ROUTER);
    _routeDestTo(address(verifier));

    string memory batch = _runPause("rotation-both-live", VERSION_TAG_V2, deployment);

    address[] memory targets = new address[](2);
    targets[0] = address(verifier);
    targets[1] = address(verifierV2);
    _assertPausesOf(batch, targets);
  }

  function test_run_rotation_declaredUnconfigured_stillPausesRouted() public {
    Types.Deployment memory deployment = _rotationDeployment();
    _configureDestOn(verifier, ROUTER);
    _routeDestTo(address(verifier));

    string memory batch = _runPause("rotation-declared-unconfigured", VERSION_TAG_V2, deployment);

    _assertSinglePauseOf(batch, address(verifier));
  }

  function test_run_rotation_routedAlreadyPaused_pausesDeclared() public {
    Types.Deployment memory deployment = _rotationDeployment();
    _configureDestOn(verifier, address(0));
    _configureDestOn(verifierV2, ROUTER);
    _routeDestTo(address(verifier));

    string memory batch = _runPause("rotation-routed-paused", VERSION_TAG_V2, deployment);

    _assertSinglePauseOf(batch, address(verifierV2));
  }

  function test_run_rotation_bothPaused_stagesNothing() public {
    Types.Deployment memory deployment = _rotationDeployment();
    _configureDestOn(verifier, address(0));
    _configureDestOn(verifierV2, address(0));
    _routeDestTo(address(verifier));

    string memory batch = _runPause("rotation-both-paused", VERSION_TAG_V2, deployment);

    assertFalse(vm.exists(batch), "both verifiers already paused: nothing staged");
  }

  function test_run_noRoute_pausesDeclared() public {
    _configureDestOn(verifier, ROUTER);

    string memory batch = _runPause("no-route", VERSION_TAG, _fixtureDeployment("zz-scratch-src-chain"));

    _assertSinglePauseOf(batch, address(verifier));
  }

  function test_run_noRoute_declaredUnconfigured_stagesNothing() public {
    string memory batch = _runPause("no-route-unconfigured", VERSION_TAG, _fixtureDeployment("zz-scratch-src-chain"));

    assertFalse(vm.exists(batch), "no route and declared never configured: nothing staged");
  }

  // ---------------------------------------------------------------------------
  //  run: verifiers with different owners never share a batch
  // ---------------------------------------------------------------------------

  address internal constant OTHER_OWNER = address(0x07E5);

  function test_run_rotation_differentOwners_pausesOnlyRouted() public {
    Types.Deployment memory deployment = _rotationDeployment();
    _configureDestOn(verifier, ROUTER);
    _configureDestOn(verifierV2, ROUTER);
    _routeDestTo(address(verifier));
    _giveV2To(OTHER_OWNER);

    string memory batch = _runPause("owners-routed", VERSION_TAG_V2, deployment);

    // The active route's pause is executable by its own owner alone.
    _assertSinglePauseOf(batch, address(verifier));
    assertFalse(
      vm.exists("out/safe/test/pause-lane-owners-routed/pause-lane-zz-scratch-owners-routed-declared.json"),
      "the declared verifier's pause is left to its own run"
    );
  }

  function test_run_rotation_differentOwners_declaredTargetPausesOnlyDeclared() public {
    Types.Deployment memory deployment = _rotationDeployment();
    _configureDestOn(verifier, ROUTER);
    _configureDestOn(verifierV2, ROUTER);
    _routeDestTo(address(verifier));
    _giveV2To(OTHER_OWNER);

    string memory batch =
      _runPauseAs("owners-declared", VERSION_TAG_V2, deployment, OTHER_OWNER, PauseLane.Target.DECLARED);

    _assertSinglePauseOf(batch, address(verifierV2));
  }

  function test_run_rotation_differentOwners_routedAlreadyPaused_pausesDeclared() public {
    // Only one call is needed, so it goes in the default batch whatever its owner.
    Types.Deployment memory deployment = _rotationDeployment();
    _configureDestOn(verifier, address(0));
    _configureDestOn(verifierV2, ROUTER);
    _routeDestTo(address(verifier));
    _giveV2To(OTHER_OWNER);

    string memory batch =
      _runPauseAs("owners-routed-paused", VERSION_TAG_V2, deployment, OTHER_OWNER, PauseLane.Target.ROUTED);

    _assertSinglePauseOf(batch, address(verifierV2));
  }

  function test_run_safeNotOwner_reverts() public {
    Types.Deployment memory deployment = _rotationDeployment();
    _configureDestOn(verifier, ROUTER);
    _routeDestTo(address(verifier));

    vm.expectRevert();
    this.runPauseExternal("not-owner", VERSION_TAG, deployment, address(0x5AFE), PauseLane.Target.ROUTED);
  }

  function test_run_declaredTarget_revertsWhenDeclaredIsRouted() public {
    _configureDestOn(verifier, ROUTER);
    _routeDestTo(address(verifier));
    Types.Deployment memory deployment = _fixtureDeployment("zz-scratch-src-chain");

    vm.expectRevert(
      bytes(
        "PauseLane: PAUSE_TARGET=declared, but the resolver already routes to the declared verifier - run without it"
      )
    );
    this.runPauseExternal("declared-is-routed", VERSION_TAG, deployment, address(this), PauseLane.Target.DECLARED);
  }

  /// @dev External so vm.expectRevert sees the revert.
  function runPauseExternal(
    string memory name,
    bytes4 tag,
    Types.Deployment memory deployment,
    address safe,
    PauseLane.Target target
  ) external returns (string memory) {
    return _runPauseAs(name, tag, deployment, safe, target);
  }

  function test_parseTarget() public view {
    assertEq(uint256(script.parseTarget("")), uint256(PauseLane.Target.ROUTED), "unset is routed");
    assertEq(uint256(script.parseTarget("routed")), uint256(PauseLane.Target.ROUTED));
    assertEq(uint256(script.parseTarget("declared")), uint256(PauseLane.Target.DECLARED));
  }

  function test_parseTarget_revertsOnUnknown() public {
    vm.expectRevert(bytes("PauseLane: PAUSE_TARGET must be routed or declared, got \"both\""));
    // the call reverts; there is no value to use
    // forge-lint: disable-next-line(unused-return)
    script.parseTarget("both");
  }
}

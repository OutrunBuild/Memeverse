// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {console2} from "forge-std/Script.sol";

import {BaseScript} from "./BaseScript.s.sol";

import {IMemeverseRegistrar, IMemeverseRegistrationCenter} from "../src/verse/interfaces/IMemeverseRegistrar.sol";

/// @dev Read-side getters that live on the deployed center but are absent from
///      `IMemeverseRegistrationCenter` (the repo interface only carries the writer side).
interface IRegistrationCenterConfig {
    function supportedUAssets(address uAsset) external view returns (bool);
    function minDurationDays() external view returns (uint256);
    function maxDurationDays() external view returns (uint256);
}

/// @notice Registers one memeverse on live deployed contracts via the center-chain local registrar.
/// @dev Run on the CENTER chain (the chain hosting MemeverseRegistrationCenter) — the center fans the
///      registration out to every remote chain in `omnichainIds` through LayerZero. All knobs are env-
///      driven; see `_loadParams`. Simulation without --broadcast performs every check and quote
///      without sending anything.
///
///      Quote/headroom semantics: `registerAtCenter` requires `msg.value == value` and the center only
///      requires `msg.value >= quoteSend(...)`; the residual sits on the center as owner-sweepable gas
///      dust. A 20% headroom over the quote therefore costs dust at worst and shields the broadcast
///      against LZ fee drift between script simulation and the actual broadcast block.
contract RegisterMemeverse is BaseScript {
    uint256 internal constant QUOTE_HEADROOM_DENOM = 5; // +1/5 = +20% over the quoted LZ fee

    address internal UUSD;
    address internal REGISTRAR;
    address internal REGISTRATION_CENTER;

    string internal VERSE_NAME;
    string internal VERSE_SYMBOL;
    string internal VERSE_URI;
    string internal VERSE_DESC;
    uint256 internal VERSE_DURATION_DAYS;
    bool internal VERSE_FLASH_GENESIS;
    uint32[] internal OMNICHAIN_IDS;

    function setUp() public override {
        super.setUp();

        UUSD = vm.envAddress("UUSD");
        REGISTRAR = vm.envAddress("MEMEVERSE_REGISTRAR");
        REGISTRATION_CENTER = vm.envAddress("MEMEVERSE_REGISTRATION_CENTER");

        VERSE_NAME = vm.envOr("VERSE_NAME", string("Test Universe"));
        VERSE_SYMBOL = vm.envOr("VERSE_SYMBOL", string("TUNI"));
        VERSE_URI = vm.envOr("VERSE_URI", string("ipfs://test-universe"));
        VERSE_DESC = vm.envOr("VERSE_DESC", string("Cross-chain test memeverse with UUSD as genesis asset"));
        VERSE_DURATION_DAYS = vm.envOr("VERSE_DURATION_DAYS", uint256(30));
        VERSE_FLASH_GENESIS = vm.envOr("VERSE_FLASH_GENESIS", uint256(1)) != 0;

        OMNICHAIN_IDS = _parseChainIds(vm.envOr("VERSE_OMNICHAIN_IDS", string("11155111,84532,421614")));
    }

    function run() external broadcaster {
        _printParams();

        IRegistrationCenterConfig config = IRegistrationCenterConfig(REGISTRATION_CENTER);
        require(config.supportedUAssets(UUSD), "UUSD not whitelisted on the registration center");
        require(
            IMemeverseRegistrationCenter(REGISTRATION_CENTER).previewRegistration(VERSE_SYMBOL),
            "symbol locked or invalid"
        );
        require(
            VERSE_DURATION_DAYS >= config.minDurationDays() && VERSE_DURATION_DAYS <= config.maxDurationDays(),
            "durationDays outside the center's allowed range"
        );

        IMemeverseRegistrationCenter.RegistrationParam memory param = _registrationParam();
        IMemeverseRegistrar registrar = IMemeverseRegistrar(REGISTRAR);
        uint256 quotedFee = registrar.quoteRegister(param, 0);
        uint256 feeWithHeadroom = quotedFee + quotedFee / QUOTE_HEADROOM_DENOM;

        console2.log("quoted LZ fan-out fee (wei):", quotedFee);
        console2.log("fee sent incl. 20%% headroom (wei):", feeWithHeadroom);

        require(quotedFee > 0, "quoted fee is zero: no remote target in omnichainIds?");
        require(deployer.balance > feeWithHeadroom, "broadcaster native balance below the quoted fee");

        registrar.registerAtCenter{value: feeWithHeadroom}(param, uint128(feeWithHeadroom));
        console2.log("registerAtCenter ok");

        console2.log("verse symbol:", VERSE_SYMBOL);
        console2.log("verify next: symbolRegistry / getMemeverseByVerseId on every target chain");
    }

    function _registrationParam() internal view returns (IMemeverseRegistrationCenter.RegistrationParam memory) {
        return IMemeverseRegistrationCenter.RegistrationParam({
            name: VERSE_NAME,
            symbol: VERSE_SYMBOL,
            uri: VERSE_URI,
            desc: VERSE_DESC,
            communities: new string[](0),
            durationDays: VERSE_DURATION_DAYS,
            omnichainIds: OMNICHAIN_IDS,
            uAsset: UUSD,
            flashGenesis: VERSE_FLASH_GENESIS
        });
    }

    function _printParams() internal view {
        console2.log("broadcaster:", deployer);
        console2.log("registrar:", REGISTRAR);
        console2.log("registration center:", REGISTRATION_CENTER);
        console2.log("uAsset (UUSD):", UUSD);
        console2.log("name:", VERSE_NAME);
        console2.log("symbol:", VERSE_SYMBOL);
        console2.log("uri:", VERSE_URI);
        console2.log("desc:", VERSE_DESC);
        console2.log("durationDays:", VERSE_DURATION_DAYS);
        console2.log("flashGenesis:", VERSE_FLASH_GENESIS ? 1 : 0);
        for (uint256 i = 0; i < OMNICHAIN_IDS.length; ++i) {
            console2.log("omnichainIds[i]:", OMNICHAIN_IDS[i]);
        }
    }

    function _parseChainIds(string memory csv) internal pure returns (uint32[] memory ids) {
        bytes memory raw = bytes(csv);
        uint256 count = 1;
        for (uint256 i = 0; i < raw.length; ++i) {
            if (raw[i] == ",") ++count;
        }
        ids = new uint32[](count);
        uint256 idx;
        uint256 start;
        for (uint256 i = 0; i <= raw.length; ++i) {
            if (i == raw.length || raw[i] == ",") {
                ids[idx++] = uint32(_parseUint(_slice(raw, start, i)));
                start = i + 1;
            }
        }
    }

    function _slice(bytes memory raw, uint256 start, uint256 end) internal pure returns (string memory) {
        bytes memory out = new bytes(end - start);
        for (uint256 i = start; i < end; ++i) {
            out[i - start] = raw[i];
        }
        return string(out);
    }

    function _parseUint(string memory s) internal pure returns (uint256 v) {
        bytes memory b = bytes(s);
        for (uint256 i = 0; i < b.length; ++i) {
            require(b[i] >= "0" && b[i] <= "9", "VERSE_OMNICHAIN_IDS: non-numeric chain id");
            v = v * 10 + (uint8(b[i]) - uint8(bytes1("0")));
        }
    }
}

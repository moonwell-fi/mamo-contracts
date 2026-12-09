// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {Vm} from "@forge-std/Vm.sol";
import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";

/// @dev Read native B20 metadata on the node at the current fork block, before any local stand-in.
library PinnedNativeStockDecimals {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    function read(address token) internal returns (uint8) {
        bytes memory tag = bytes(Strings.toHexString(block.number));
        // JSON-RPC quantities must not contain a leading zero nibble.
        if (tag.length > 3 && tag[2] == "0") {
            for (uint256 j = 2; j + 1 < tag.length; j++) {
                tag[j] = tag[j + 1];
            }
            assembly ("memory-safe") { mstore(tag, sub(mload(tag), 1)) }
        }
        bytes memory result = vm.rpc(
            "eth_call", string.concat('[{"to":"', vm.toString(token), '","data":"0x313ce567"},"', string(tag), '"]')
        );
        return abi.decode(result, (uint8));
    }
}

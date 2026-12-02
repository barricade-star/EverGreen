// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @title Evergreen (EVG)
/// @notice Fixed-supply token. The entire supply is minted once at deployment; there is no mint function.
contract EvergreenToken is ERC20 {
    uint256 public constant TOTAL_SUPPLY = 1_000_000_000 ether;

    constructor(address recipient) ERC20("Evergreen", "EVG") {
        _mint(recipient, TOTAL_SUPPLY);
    }
}

// SPDX-License-Identifier: MIT

pragma solidity ^0.6.0;

library console {
    function log(string memory, uint256, address, uint256) internal pure {}
    function log(string memory, uint256, bool, uint256) internal pure {}
    function log(string memory, uint256, address) internal pure {}
    function log(string memory, bool, string memory) internal pure {}
}

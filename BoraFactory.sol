// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts@5.0.2/proxy/Clones.sol";

interface IBoraInit {
    function initialize(address owner) external;
}

/// @title BoraFactory · creates Bora wallets as EIP-1167 clones
/// @notice One wallet per account. Its address can be computed before it is created.
contract BoraFactory {
    /// @notice BoraWallet implementation that every clone copies.
    address public immutable implementation;

    /// @notice Wallet of each account (address(0) if it has none).
    mapping(address => address) public walletOf;

    event WalletCreated(address indexed owner, address indexed wallet);

    constructor(address impl) {
        require(impl.code.length > 0, "impl");
        implementation = impl;
    }

    /// @notice Creates and initializes the caller's wallet.
    function createWallet() external returns (address w) {
        require(walletOf[msg.sender] == address(0), "wallet exists");
        w = Clones.cloneDeterministic(implementation, _salt(msg.sender));
        IBoraInit(w).initialize(msg.sender);
        walletOf[msg.sender] = w;
        emit WalletCreated(msg.sender, w);
    }

    /// @notice Address the wallet of an account will have (or has).
    function predictWallet(address owner) external view returns (address) {
        return Clones.predictDeterministicAddress(implementation, _salt(owner));
    }

    function _salt(address owner) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(owner)));
    }
}

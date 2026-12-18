// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/**
 * @title MamoTipVault
 * @notice Holds tips in a single asset for each depositor. A depositor can withdraw their balance at any time; a
 *         small withdrawal fee goes to the fee recipient set by the owner.
 */
contract MamoTipVault is Ownable {
    using SafeERC20 for IERC20;

    /// @notice Withdrawal fee, in basis points
    uint256 public constant FEE_BPS = 10;
    uint256 internal constant BPS = 10_000;

    IERC20 public immutable asset;

    address public feeRecipient;
    uint256 public totalDeposits;
    mapping(address => uint256) public balanceOf;

    event Deposited(address indexed account, uint256 amount);
    event Withdrawn(address indexed account, uint256 amount, uint256 fee);
    event FeeRecipientSet(address indexed feeRecipient);
    event Recovered(address indexed token, address indexed to, uint256 amount);

    error ZeroAmount();
    error ZeroAddress();
    error InsufficientBalance(uint256 balance, uint256 amount);

    constructor(IERC20 asset_, address owner_, address feeRecipient_) Ownable(owner_) {
        if (address(asset_) == address(0) || feeRecipient_ == address(0)) revert ZeroAddress();
        asset = asset_;
        feeRecipient = feeRecipient_;
        emit FeeRecipientSet(feeRecipient_);
    }

    function deposit(uint256 amount) external {
        if (amount == 0) revert ZeroAmount();
        balanceOf[msg.sender] += amount;
        totalDeposits += amount;
        asset.safeTransferFrom(msg.sender, address(this), amount);
        emit Deposited(msg.sender, amount);
    }

    function withdraw(uint256 amount) external {
        if (amount == 0) revert ZeroAmount();
        uint256 balance = balanceOf[msg.sender];
        if (balance < amount) revert InsufficientBalance(balance, amount);
        balanceOf[msg.sender] = balance - amount;
        totalDeposits -= amount;

        uint256 fee = amount * FEE_BPS / BPS;
        asset.safeTransfer(feeRecipient, fee);
        asset.safeTransfer(msg.sender, amount - fee);
        emit Withdrawn(msg.sender, amount, fee);
    }

    function setFeeRecipient(address feeRecipient_) external onlyOwner {
        if (feeRecipient_ == address(0)) revert ZeroAddress();
        feeRecipient = feeRecipient_;
        emit FeeRecipientSet(feeRecipient_);
    }

    /// @notice Returns tokens sent to the vault by mistake
    function recover(IERC20 token, address to, uint256 amount) external {
        if (to == address(0)) revert ZeroAddress();
        token.safeTransfer(to, amount);
        emit Recovered(address(token), to, amount);
    }
}

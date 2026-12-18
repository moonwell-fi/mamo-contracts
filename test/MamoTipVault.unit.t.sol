// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {MamoTipVault} from "@contracts/MamoTipVault.sol";
import {Test} from "@forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

contract TipToken is ERC20("Tip", "TIP") {
    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract MamoTipVaultUnitTest is Test {
    TipToken internal token;
    MamoTipVault internal vault;
    address internal owner = makeAddr("owner");
    address internal feeRecipient = makeAddr("feeRecipient");
    address internal alice = makeAddr("alice");

    function setUp() public {
        token = new TipToken();
        vault = new MamoTipVault(IERC20(address(token)), owner, feeRecipient);
        token.mint(alice, 1_000e6);
        vm.prank(alice);
        token.approve(address(vault), type(uint256).max);
    }

    function test_depositAndWithdraw_chargesFee() public {
        vm.startPrank(alice);
        vault.deposit(1_000e6);
        vault.withdraw(1_000e6);
        vm.stopPrank();

        assertEq(vault.balanceOf(alice), 0);
        assertEq(vault.totalDeposits(), 0);
        assertEq(token.balanceOf(feeRecipient), 1e6);
        assertEq(token.balanceOf(alice), 999e6);
    }

    function test_withdraw_revertsAboveBalance() public {
        vm.prank(alice);
        vault.deposit(10e6);
        vm.expectRevert(abi.encodeWithSelector(MamoTipVault.InsufficientBalance.selector, 10e6, 11e6));
        vm.prank(alice);
        vault.withdraw(11e6);
    }

    function test_setFeeRecipient_onlyOwner() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vm.prank(alice);
        vault.setFeeRecipient(alice);

        vm.prank(owner);
        vault.setFeeRecipient(alice);
        assertEq(vault.feeRecipient(), alice);
    }
}

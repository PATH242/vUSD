// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {vUSD} from "../src/vUSD.sol";
import "openzeppelin-contracts/contracts/token/ERC20/ERC20.sol";

contract MockERC20 is ERC20 {
    constructor(string memory name_, string memory symbol_) ERC20(name_, symbol_) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract FailingERC20 is ERC20 {
    constructor() ERC20("FailToken", "FAIL") {}

    // Allow minting for tests
    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    // Override transferFrom to always fail
    function transferFrom(address, address, uint256) public pure override returns (bool) {
        return false; // always fail
    }
}

contract vUSDTest is Test {
    vUSD public token;
    MockERC20 public dai;

    address owner = address(this); // test contract deploys vUSD
    address alice = address(0xA11CE);
    address bob = address(0xB0B);

    function setUp() public {
        token = new vUSD();

        // Deploy mock ERC20 collateral
        dai = new MockERC20("DAI", "DAI");

        // Give alice some DAI
        dai.mint(alice, 1_000_000e18); // 1 million DAI with 18 decimals
    }

    /*//////////////////////////////////////////////////////////////
                              MINT
    //////////////////////////////////////////////////////////////*/

    function testOwnerCanMint() public {
        token.mint(alice, 1_000_000); // 1 vUSD (6 decimals)
        assertEq(token.balanceOf(alice), 1_000_000);
        assertEq(token.totalSupply(), 1_000_000);
    }

    function testNonOwnerCannotMint() public {
        vm.prank(alice);
        vm.expectRevert();
        token.mint(alice, 1_000_000);
    }

    /*//////////////////////////////////////////////////////////////
                              BURN
    //////////////////////////////////////////////////////////////*/

    function testOwnerCanBurn() public {
        token.mint(alice, 1_000_000);
        token.burn(alice, 400_000);
        assertEq(token.balanceOf(alice), 600_000);
        assertEq(token.totalSupply(), 600_000);
    }

    function testNonOwnerCannotBurn() public {
        token.mint(alice, 1_000_000);
        vm.prank(alice);
        vm.expectRevert();
        token.burn(alice, 100_000);
    }

    /*//////////////////////////////////////////////////////////////
                         COLLATERAL CONFIG
    //////////////////////////////////////////////////////////////*/

    function testOwnerCanSetCollateralRatio() public {
        uint256 newRatio = 1.5e18;
        vm.expectEmit(true, false, false, true);
        emit vUSD.CollateralRatioUpdated(0, newRatio);
        token.setCollateralRatio(newRatio);
        assertEq(token.collateralRatio(), newRatio);
    }

    function testNonOwnerCannotSetCollateralRatio() public {
        vm.prank(alice);
        vm.expectRevert();
        token.setCollateralRatio(1.2e18);
    }

    function testCollateralRatioCannotBeZero() public {
        vm.expectRevert(abi.encodeWithSelector(vUSD.InvalidCollateralRatio.selector, 0));
        token.setCollateralRatio(0);
    }

    /*//////////////////////////////////////////////////////////////
                         COLLATERAL PRICE
    //////////////////////////////////////////////////////////////*/

    function testOwnerCanSetCollateralPrice() public {
        uint256 price = 2e18;
        vm.expectEmit(true, false, false, true);
        emit vUSD.CollateralPriceUpdated(address(bob), 0, price);
        token.setCollateralPrice(address(bob), price);
        assertEq(token.collateralPrice(address(bob)), price);
    }

    function testNonOwnerCannotSetCollateralPrice() public {
        vm.prank(alice);
        vm.expectRevert();
        token.setCollateralPrice(address(bob), 3e18);
    }

    function testCollateralPriceCannotBeZero() public {
        vm.expectRevert(abi.encodeWithSelector(vUSD.InvalidCollateralPrice.selector, 0));
        token.setCollateralPrice(address(bob), 0);
    }

    /*//////////////////////////////////////////////////////////////
                        ALLOWED COLLATERAL
    //////////////////////////////////////////////////////////////*/

    function testOwnerCanSetAllowedCollateral() public {
        vm.expectEmit(true, false, false, true);
        emit vUSD.AllowedCollateralUpdated(address(bob), false, true);
        token.setAllowedCollateral(address(bob), true);
        assertTrue(token.isAllowedCollateral(address(bob)));
    }

    function testNonOwnerCannotSetAllowedCollateral() public {
        vm.prank(alice);
        vm.expectRevert();
        token.setAllowedCollateral(address(bob), true);
    }

    /*//////////////////////////////////////////////////////////////
                          LOCK COLLATERAL
    //////////////////////////////////////////////////////////////*/

    function testLockCollateralSuccess() public {
        // Set up protocol config
        token.setAllowedCollateral(address(dai), true);
        token.setCollateralPrice(address(dai), 1e18); // $1 per token
        token.setCollateralRatio(2e18); // 2:1 ratio

        uint256 depositAmount = 500e18; // 500 DAI

        // Alice approves the vUSD contract
        vm.startPrank(alice);
        dai.approve(address(token), depositAmount);

        // Expect events
        vm.expectEmit(true, true, false, true);
        emit vUSD.CollateralLocked(alice, address(dai), depositAmount);

        uint256 collateralValue = (depositAmount * 1e18) / 1e18;
        uint256 maxMintable = (collateralValue * 1e18) / 2e18;

        vm.expectEmit(true, false, false, true);
        emit vUSD.vUSDMinted(alice, maxMintable);

        // Lock collateral and mint
        token.lockCollateral(address(dai), depositAmount);
        vm.stopPrank();

        // Check balances
        assertEq(token.collateralBalances(alice, address(dai)), depositAmount);
        assertEq(token.debt(alice), maxMintable);
        assertEq(token.balanceOf(alice), maxMintable);

        // Check contract received collateral
        assertEq(dai.balanceOf(address(token)), depositAmount);
    }

    function testLockCollateralFailsForZeroAmount() public {
        token.setAllowedCollateral(address(dai), true);
        vm.startPrank(alice);
        vm.expectRevert(abi.encodeWithSelector(vUSD.InvalidAmount.selector, 0));
        token.lockCollateral(address(dai), 0);
        vm.stopPrank();
    }

    function testLockCollateralFailsForUnallowedAsset() public {
        uint256 depositAmount = 100e18;
        vm.startPrank(alice);
        vm.expectRevert(abi.encodeWithSelector(vUSD.CollateralNotAllowed.selector, address(dai)));
        token.lockCollateral(address(dai), depositAmount);
        vm.stopPrank();
    }

    function testLockCollateralTransferFails() public {
        FailingERC20 failToken = new FailingERC20();

        // Set protocol config to allow this asset
        token.setAllowedCollateral(address(failToken), true);
        token.setCollateralPrice(address(failToken), 1e18);
        token.setCollateralRatio(2e18);

        uint256 depositAmount = 100e18;

        vm.startPrank(alice);
        failToken.mint(alice, depositAmount);
        failToken.approve(address(token), depositAmount);

        // Expect TransferFailed custom error
        vm.expectRevert(abi.encodeWithSelector(vUSD.TransferFailed.selector, alice, address(failToken), depositAmount));
        token.lockCollateral(address(failToken), depositAmount);
        vm.stopPrank();
    }

    function testUnlockPartialCollateral() public {
        // Setup: allow DAI, set price and ratio
        token.setAllowedCollateral(address(dai), true);
        token.setCollateralPrice(address(dai), 1e18);
        token.setCollateralRatio(2e18);

        uint256 depositAmount = 500e18; // 500 DAI

        // Alice locks collateral and receives vUSD
        vm.startPrank(alice);
        dai.approve(address(token), depositAmount);
        token.lockCollateral(address(dai), depositAmount);

        uint256 initialDebt = token.debt(alice);
        uint256 initialBalance = token.balanceOf(alice);

        // Alice unlocks half of her collateral
        uint256 unlockAmount = 250e18;

        // Compute expected vUSD burn exactly like the contract
        uint256 price = token.collateralPrice(address(dai));
        uint256 ratio = token.collateralRatio();
        uint256 collateralValue = (unlockAmount * price) / 1e18;
        uint256 expectedBurn = (collateralValue * 1e18) / ratio;

        if (expectedBurn > initialDebt) expectedBurn = initialDebt;

        // Expect events
        vm.expectEmit(true, true, false, true);
        emit vUSD.CollateralUnlocked(alice, address(dai), unlockAmount);

        // vm.expectEmit(true, false, false, true);
        // emit vUSD.vUSDBurned(alice, expectedBurn);

        // Unlock collateral
        token.unlockCollateral(address(dai), unlockAmount);
        vm.stopPrank();

        // Check updated collateral and debt
        assertEq(token.collateralBalances(alice, address(dai)), depositAmount - unlockAmount);
        assertEq(token.debt(alice), initialDebt - expectedBurn);

        // Check Alice's vUSD balance decreased
        assertEq(token.balanceOf(alice), initialBalance - expectedBurn);

        // Check collateral returned
        assertEq(dai.balanceOf(address(token)), unlockAmount);
    }

    function testUnlockFullCollateral() public {
        // Setup: allow DAI
        token.setAllowedCollateral(address(dai), true);
        token.setCollateralPrice(address(dai), 1e18);
        token.setCollateralRatio(2e18);

        uint256 depositAmount = 500e18; // 500 DAI

        // Alice locks some collateral normally
        vm.startPrank(alice);
        dai.approve(address(token), depositAmount);
        token.lockCollateral(address(dai), depositAmount);

        uint256 initialBalance = dai.balanceOf(alice);

        // Alice unlocks collateral
        vm.expectEmit(true, true, false, true);
        emit vUSD.CollateralUnlocked(alice, address(dai), depositAmount);

        token.unlockCollateral(address(dai), depositAmount);
        vm.stopPrank();

        // All collateral returned, debt remains 0
        assertEq(token.collateralBalances(alice, address(dai)), 0);
        assertEq(token.debt(alice), 0);
        assertEq(token.balanceOf(alice), 0);
        assertEq(dai.balanceOf(alice), initialBalance + depositAmount);
    }

    function testUnlockCollateralFailsForZeroAmount() public {
        vm.startPrank(alice);
        vm.expectRevert(abi.encodeWithSelector(vUSD.InvalidAmount.selector, 0));
        token.unlockCollateral(address(dai), 0);
        vm.stopPrank();
    }

    function testUnlockCollateralFailsForTooMuch() public {
        // Setup: allow DAI, set price and ratio
        token.setAllowedCollateral(address(dai), true);
        token.setCollateralPrice(address(dai), 1e18);
        token.setCollateralRatio(2e18);

        uint256 depositAmount = 500e18;

        // Alice locks some collateral normally
        vm.startPrank(alice);
        dai.approve(address(token), depositAmount);
        token.lockCollateral(address(dai), depositAmount);

        vm.expectRevert(abi.encodeWithSelector(vUSD.InsufficientCollateral.selector, depositAmount, depositAmount + 1));
        token.unlockCollateral(address(dai), depositAmount + 1);
        vm.stopPrank();
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/**
 * @title  MiniLendingVault
 * @notice Technical interview exercise — a simplified lending vault.
 *
 * Decimals
 *   USDC has 6 decimals. Vault shares have 18 (default ERC20). You will need
 *   to bridge the gap explicitly in `deposit` and in `sharePriceUSDC`.
 *
 * Reflexivity (read before writing math)
 *   Share price = totalSupplied / totalSupply(). Borrowing reduces
 *   totalSupplied (USDC leaves the vault), which reduces share price, which
 *   reduces the borrower's own collateral value. A max-LTV borrow can leave
 *   the borrower instantly liquidatable. INTENTIONAL — Task 4 explicitly
 *   grades how you reason about the bad-debt scenario this creates. Do not
 *   "fix" the reflexivity. If you would design this differently in
 *   production, mention it in your trade-off note instead.
 *
 * Trade-off note (bad-debt edge case, Task 4)
 *   `liquidate` never reverts on bad debt and never socializes the loss
 *   across other share holders: the liquidator always pays the full
 *   outstanding debt and receives 100% of the user's shares, even when
 *   those shares are worth less than the debt at that moment. I chose
 *   "liquidator absorbs" over "revert" because reverting would strand bad
 *   debt on the books forever with no recovery path at all, and over
 *   "socialize across holders" because mutualizing losses onto depositors
 *   who did nothing wrong adds real accounting complexity (tracking a
 *   loss-per-share index) that this scaffold's single `totalSupplied`
 *   variable isn't built for. The honest cost of this choice: with no
 *   liquidation bonus, a rational liquidator won't voluntarily eat a loss,
 *   so bad-debt positions can sit unliquidated in practice — in production
 *   I'd add a liquidation bonus and/or an insurance fund to make bad-debt
 *   liquidations economically rational, without touching the reflexivity
 *   itself.
 */
contract MiniLendingVault is ERC20 {
    using SafeERC20 for IERC20;

    // ── Immutables ───────────────────────────────────────────────────────

    IERC20 public immutable USDC;

    // ── Risk parameters ──────────────────────────────────────────────────

    /// @notice Max loan-to-value at borrow time (75%).
    uint256 public constant MAX_LTV_BPS = 7500; // 75%
    /// @notice Health-factor weighting (80%).
    uint256 public constant LIQ_THRESHOLD_BPS = 8000; // 80%
    /// @notice Denominator for BPS math.
    uint256 public constant BPS_DENOMINATOR = 10_000; // 100%
    /// @notice Scale factor for the health-factor return value.
    uint256 public constant HF_SCALE = 1e18; // 100%

    // ── State ────────────────────────────────────────────────────────────

    /// @notice Total USDC currently held by the vault as supply
    ///         (deposits + repayments − borrows still outstanding).
    uint256 public totalSupplied;

    /// @notice Outstanding debt per user, denominated in USDC (6 decimals).
    mapping(address => uint256) public debtOf;

    // ── Errors ───────────────────────────────────────────────────────────

    error ZeroAmount();
    error InsufficientCollateral();
    error NotLiquidatable();
    error WouldBeLiquidatable();

    // ── Events ───────────────────────────────────────────────────────────

    event Deposited(address indexed user, uint256 assets, uint256 shares);
    event Withdrawn(address indexed user, uint256 shares, uint256 assets);
    event Borrowed(address indexed user, uint256 amount);
    event Liquidated(address indexed liquidator, address indexed user, uint256 debtRepaid, uint256 sharesSeized);

    // ── Constructor ──────────────────────────────────────────────────────

    constructor(address _usdc) ERC20("Mini Vault Share", "mvSHARE") {
        USDC = IERC20(_usdc);
    }

    // ── TASK 1 — deposit ─────────────────────────────────────────────────
    function deposit(uint256 assets) external returns (uint256 sharesMinted) {
        if (assets == 0) revert ZeroAmount();

        if (totalSupply() == 0) {
            // First deposit: no share price exists yet. Bridge USDC's 6
            // decimals to the share token's 18 decimals so 1 USDC ~= 1 share.
            sharesMinted = assets * 1e12;
        } else {
            // Proportional to the current share price.
            sharesMinted = (assets * totalSupply()) / totalSupplied;
        }

        totalSupplied += assets;
        _mint(msg.sender, sharesMinted);

        USDC.safeTransferFrom(msg.sender, address(this), assets);

        emit Deposited(msg.sender, assets, sharesMinted);
    }

    // ── TASK 2 — borrow ──────────────────────────────────────────────────
    function borrow(uint256 amount) external {
        if (amount == 0) revert ZeroAmount();

        uint256 collateralValue = collateralValueUSDC(msg.sender);
        uint256 newDebt = debtOf[msg.sender] + amount; // cumulative, not just `amount`

        if (newDebt * BPS_DENOMINATOR > collateralValue * MAX_LTV_BPS) {
            revert InsufficientCollateral();
        }

        debtOf[msg.sender] = newDebt;
        totalSupplied -= amount;

        USDC.safeTransfer(msg.sender, amount);

        emit Borrowed(msg.sender, amount);
    }

    // ── TASK 3 — getHealthFactor ─────────────────────────────────────────
    function getHealthFactor(address user) public view returns (uint256) {
        uint256 debt = debtOf[user];
        if (debt == 0) return type(uint256).max; // check zero-debt first — avoids div-by-zero

        uint256 collateralValue = collateralValueUSDC(user);
        return (collateralValue * LIQ_THRESHOLD_BPS * HF_SCALE) / (debt * BPS_DENOMINATOR);
    }

    // ── TASK 4 — liquidate ───────────────────────────────────────────────
    function liquidate(address user) external {
        if (getHealthFactor(user) >= HF_SCALE) revert NotLiquidatable();

        uint256 debt = debtOf[user];
        uint256 seizedShares = balanceOf(user);

        // Bad-debt choice: "liquidator absorbs" — see trade-off note above.
        // No special-casing when collateralValueUSDC(user) < debt: the
        // liquidator always pays the full debt and always receives all
        // shares, whatever they're currently worth.
        debtOf[user] = 0;
        totalSupplied += debt;
        _transfer(user, msg.sender, seizedShares);

        USDC.safeTransferFrom(msg.sender, address(this), debt);

        emit Liquidated(msg.sender, user, debt, seizedShares);
    }

    // ── TASK 5 — withdraw ────────────────────────────────────────────────
    function withdraw(uint256 shares) external returns (uint256 assetsReturned) {
        if (shares == 0) revert ZeroAmount();

        assetsReturned = (shares * sharePriceUSDC()) / 1e18;

        // Burn + update state FIRST, then re-derive HF from post-burn state.
        _burn(msg.sender, shares);
        totalSupplied -= assetsReturned;

        if (getHealthFactor(msg.sender) < HF_SCALE) revert WouldBeLiquidatable();

        USDC.safeTransfer(msg.sender, assetsReturned);

        emit Withdrawn(msg.sender, shares, assetsReturned);
    }

    // ── Helper views — provided, DO NOT modify bodies ──────────────────

    /// @notice USDC value of 1e18 shares (share price in USDC, 6-decimal output).
    function sharePriceUSDC() public view returns (uint256) {
        if (totalSupply() == 0) return 1e6;
        return (totalSupplied * 1e18) / totalSupply();
    }

    /// @notice USDC value of a user's entire share balance.
    function collateralValueUSDC(address user) public view returns (uint256) {
        return (balanceOf(user) * sharePriceUSDC()) / 1e18;
    }
}
//SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@uniswap/v2-periphery/contracts/interfaces/IUniswapV2Router02.sol";
import "@uniswap/v2-core/contracts/interfaces/IUniswapV2Factory.sol";

contract MemeCoin is ERC20, Ownable, ReentrancyGuard {
    // ---- Fees (basis points: 10000 = 100%) ----
    uint16 public liquidityFeeBP = 300; // 3.00%
    uint16 public treasuryFeeBP = 200; // 2.00%
    uint16 public burnFeeBP = 100; // 1.00%
    uint16 public totalFeeBP = liquidityFeeBP + treasuryFeeBP + burnFeeBP;

    address public treasury; // treasury/marketing wallet

    IUniswapV2Router02 public router;
    address public pair; // token-WETH pair address (if available)

    // ---- Swap & Liquify ----
    bool private inSwap;
    bool public swapEnabled = true;
    uint256 public swapTokensAtAmount; // threshold to trigger swapAndLiquify

    // ---- Limits ----
    uint256 public maxTxAmount; // maximum tokens per tx (in token units)
    uint256 public maxWalletAmount; // maximum tokens one wallet can hold
    uint256 public dailyTxLimit = 10; // default: 10 transfers per day per address

    mapping(address => bool) public isExcludedFromFees;
    mapping(address => bool) public isExcludedFromLimits;

    // daily tx tracking
    mapping(address => uint256) public lastTxDay; // day index (timestamp / 1 days)
    mapping(address => uint256) public dailyTxCount; // count in that day

    // events
    event UpdateFees(
        uint16 liquidityFeeBP,
        uint16 treasuryFeeBP,
        uint16 burnFeeBP
    );
    event ExcludeFromFees(address indexed account, bool excluded);
    event ExcludeFromLimits(address indexed account, bool excluded);
    event SwapAndLiquify(
        uint256 tokensSwapped,
        uint256 ethReceived,
        uint256 tokensIntoLiquidity
    );
    event TreasuryFeeSent(address indexed to, uint256 amount);

    modifier lockTheSwap() {
        inSwap = true;
        _;
        inSwap = false;
    }

    constructor(
        string memory name_,
        string memory symbol_,
        uint256 initialSupply_, // e.g., 1_000_000_000 * 1e18
        address routerAddress_,
        address treasuryAddress_
    ) ERC20(name_, symbol_) Ownable(_msgSender()) {
        require(routerAddress_ != address(0), "router required");
        require(treasuryAddress_ != address(0), "treasury required");

        _mint(msg.sender, initialSupply_);

        router = IUniswapV2Router02(routerAddress_);
        treasury = treasuryAddress_;

        // defaults: thresholds based on totalSupply
        swapTokensAtAmount = totalSupply() / 10000; // 0.01% default
        maxTxAmount = totalSupply() / 100; // 1% default
        maxWalletAmount = totalSupply() / 50; // 2% default

        // exclude important addresses from fees/limits
        isExcludedFromFees[msg.sender] = true;
        isExcludedFromFees[address(this)] = true;
        isExcludedFromFees[treasury] = true;

        isExcludedFromLimits[msg.sender] = true;
        isExcludedFromLimits[address(this)] = true;
        isExcludedFromLimits[treasury] = true;

        // attempt to get pair if factory has it (may be zero until liquidity is added)
        address weth = router.WETH();
        try
            IUniswapV2Factory(router.factory()).getPair(address(this), weth)
        returns (address p) {
            pair = p;
        } catch {
            pair = address(0);
        }
    }

    // ========== Owner configurable functions ==========
    function setFees(
        uint16 _liquidityBP,
        uint16 _treasuryBP,
        uint16 _burnBP
    ) external onlyOwner {
        liquidityFeeBP = _liquidityBP;
        treasuryFeeBP = _treasuryBP;
        burnFeeBP = _burnBP;
        totalFeeBP = liquidityFeeBP + treasuryFeeBP + burnFeeBP;
        require(totalFeeBP <= 2000, "total fee too high"); // cap 20%
        emit UpdateFees(_liquidityBP, _treasuryBP, _burnBP);
    }

    function setTreasury(address _treasury) external onlyOwner {
        require(_treasury != address(0), "zero address");
        treasury = _treasury;
    }

    function setRouter(address _router) external onlyOwner {
        require(_router != address(0), "zero address");
        router = IUniswapV2Router02(_router);
        // try to update pair
        address weth = router.WETH();
        try
            IUniswapV2Factory(router.factory()).getPair(address(this), weth)
        returns (address p) {
            pair = p;
        } catch {
            pair = address(0);
        }
    }

    function setPair(address _pair) external onlyOwner {
        pair = _pair;
    }

    function setSwapTokensAtAmount(uint256 _amount) external onlyOwner {
        require(_amount > 0, "zero");
        swapTokensAtAmount = _amount;
    }

    function setSwapEnabled(bool _enabled) external onlyOwner {
        swapEnabled = _enabled;
    }

    function setMaxTxAmount(uint256 _amount) external onlyOwner {
        require(_amount >= totalSupply() / 10000, "too small");
        maxTxAmount = _amount;
    }

    function setMaxWalletAmount(uint256 _amount) external onlyOwner {
        require(_amount >= totalSupply() / 10000, "too small");
        maxWalletAmount = _amount;
    }

    function setDailyTxLimit(uint256 _limit) external onlyOwner {
        require(_limit > 0, "limit zero");
        dailyTxLimit = _limit;
    }

    function excludeFromFees(
        address account,
        bool excluded
    ) external onlyOwner {
        isExcludedFromFees[account] = excluded;
        emit ExcludeFromFees(account, excluded);
    }

    function excludeFromLimits(
        address account,
        bool excluded
    ) external onlyOwner {
        isExcludedFromLimits[account] = excluded;
        emit ExcludeFromLimits(account, excluded);
    }

    // ========== ERC20 hooks: transfer with fees & limits ==========
    function _update(
        address from,
        address to,
        uint256 amount
    ) internal override {
        require(from != address(0) && to != address(0), "zero address");
        require(amount > 0, "zero amount");

        // Enforce limits if not excluded
        if (!isExcludedFromLimits[from] && !isExcludedFromLimits[to]) {
            require(amount <= maxTxAmount, "exceeds maxTxAmount");
            if (to != pair) {
                // if recipient is not DEX pair, enforce wallet limit
                require(
                    balanceOf(to) + amount <= maxWalletAmount,
                    "exceeds maxWalletAmount"
                );
            }
            // daily tx count limit per sender
            uint256 dayIndex = block.timestamp / 1 days;
            if (lastTxDay[from] == dayIndex) {
                require(
                    dailyTxCount[from] + 1 <= dailyTxLimit,
                    "daily tx limit reached"
                );
                dailyTxCount[from] += 1;
            } else {
                lastTxDay[from] = dayIndex;
                dailyTxCount[from] = 1;
            }
        }

        uint256 contractTokenBalance = balanceOf(address(this));

        // If we have enough tokens and conditions satisfied, do swap & liquify
        if (
            contractTokenBalance >= swapTokensAtAmount &&
            !inSwap &&
            swapEnabled &&
            from != pair && // do not swap on buys (only on sells/transfers)
            from != address(this)
        ) {
            _swapAndLiquify(contractTokenBalance);
        }

        bool takeFee = !(isExcludedFromFees[from] || isExcludedFromFees[to]);

        if (!takeFee || totalFeeBP == 0) {
            super._update(from, to, amount);
            return;
        }

        // Calculate fee amounts
        uint256 feeAmount = (amount * totalFeeBP) / 10000;
        uint256 burnAmount = (amount * burnFeeBP) / 10000;
        uint256 treasuryAmount = (amount * treasuryFeeBP) / 10000;
        uint256 liquidityAmount = feeAmount - burnAmount - treasuryAmount;

        // apply fees
        if (burnAmount > 0) {
            _burn(from, burnAmount);
        }
        if (treasuryAmount > 0 && treasury != address(0)) {
            super._update(from, treasury, treasuryAmount);
            emit TreasuryFeeSent(treasury, treasuryAmount);
        }
        if (liquidityAmount > 0) {
            super._update(from, address(this), liquidityAmount); // collect for liquidity
        }

        uint256 sendAmount = amount - feeAmount;
        super._update(from, to, sendAmount);
    }

    // ========== Swap & Liquify Implementation ==========
    function _swapAndLiquify(
        uint256 contractTokenBalance
    ) internal lockTheSwap {
        // We will split the contractTokenBalance into halves: half -> ETH, half -> addLiquidity
        uint256 half = contractTokenBalance / 2;
        uint256 otherHalf = contractTokenBalance - half;

        if (half == 0 || otherHalf == 0) {
            return;
        }

        uint256 initialETHBalance = address(this).balance;

        // approve router to spend tokens
        _approve(address(this), address(router), half);

        // swap half tokens for ETH
        address[] memory path = new address[](2);
        path[0] = address(this);
        path[1] = router.WETH();

        router.swapExactTokensForETHSupportingFeeOnTransferTokens(
            half,
            0, // accept any amount
            path,
            address(this),
            block.timestamp
        );

        uint256 newETHBalance = address(this).balance - initialETHBalance;

        // add liquidity with otherHalf and newETHBalance
        _approve(address(this), address(router), otherHalf);

        if (newETHBalance > 0) {
            router.addLiquidityETH{value: newETHBalance}(
                address(this),
                otherHalf,
                0,
                0,
                owner(), // LP tokens to owner; change if you want burn/lock
                block.timestamp
            );

            emit SwapAndLiquify(half, newETHBalance, otherHalf);
        }
    }

    // ========== Helper functions for adding/removing liquidity externally ==========
    // Users can call router directly; these wrappers are conveniences.

    /// @notice convenience wrapper: user approves token to this contract then calls this to add liquidity using their tokens and sent ETH
    function addLiquidityAsSender(
        uint256 tokenAmount
    ) external payable nonReentrant {
        require(tokenAmount > 0 && msg.value > 0, "invalid args");
        // transfer token from sender to contract
        _transfer(msg.sender, address(this), tokenAmount);
        _approve(address(this), address(router), tokenAmount);

        router.addLiquidityETH{value: msg.value}(
            address(this),
            tokenAmount,
            0,
            0,
            msg.sender,
            block.timestamp
        );
    }

    /// @notice owner helper: remove LP tokens previously sent to owner or contract (owner only)
    function removeLiquidityETHForOwner(
        address lpToken,
        uint256 liquidity
    ) external onlyOwner nonReentrant {
        // lpToken must be an ERC20 pair token
        IERC20(lpToken).approve(address(router), liquidity);
        // call removeLiquidityETH on router (router address must support it)
        router.removeLiquidityETH(
            address(this),
            liquidity,
            0,
            0,
            owner(),
            block.timestamp
        );
    }

    // allow contract to receive ETH when swapping
    receive() external payable {}
}

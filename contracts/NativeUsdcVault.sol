// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

abstract contract Ownable {
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    address public owner;

    constructor() {
        owner = msg.sender;
        emit OwnershipTransferred(address(0), msg.sender);
    }

    modifier onlyOwner() {
        require(msg.sender == owner, "OWNER_ONLY");
        _;
    }

    function transferOwnership(address newOwner) external onlyOwner {
        require(newOwner != address(0), "ZERO_ADDR");
        emit OwnershipTransferred(owner, newOwner);
        owner = newOwner;
    }
}

abstract contract ReentrancyGuard {
    uint256 private constant _NOT_ENTERED = 1;
    uint256 private constant _ENTERED     = 2;
    uint256 private _status;

    constructor() { _status = _NOT_ENTERED; }

    modifier nonReentrant() {
        require(_status != _ENTERED, "REENTRANCY");
        _status = _ENTERED;
        _;
        _status = _NOT_ENTERED;
    }
}

contract ERC20Shares {
    string public name;
    string public symbol;
    uint8  public immutable decimals = 18;

    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

    constructor(string memory n, string memory s) {
        name   = n;
        symbol = s;
    }

    function approve(address spender, uint256 value) external returns (bool) {
        allowance[msg.sender][spender] = value;
        emit Approval(msg.sender, spender, value);
        return true;
    }

    function transfer(address to, uint256 value) external returns (bool) {
        _transfer(msg.sender, to, value);
        return true;
    }

    function transferFrom(address from, address to, uint256 value) external returns (bool) {
        uint256 a = allowance[from][msg.sender];
        require(a >= value, "ALLOW");
        if (a != type(uint256).max) {
            allowance[from][msg.sender] = a - value;
        }
        _transfer(from, to, value);
        return true;
    }

    function _transfer(address from, address to, uint256 value) internal {
        require(to != address(0), "TO_ZERO");
        uint256 b = balanceOf[from];
        require(b >= value, "BAL");
        unchecked {
            balanceOf[from] = b - value;
            balanceOf[to]   += value;
        }
        emit Transfer(from, to, value);
    }

    function _mint(address to, uint256 value) internal {
        require(to != address(0), "MINT_ZERO");
        totalSupply      += value;
        balanceOf[to]    += value;
        emit Transfer(address(0), to, value);
    }

    function _burn(address from, uint256 value) internal {
        uint256 b = balanceOf[from];
        require(b >= value, "BURN");
        unchecked {
            balanceOf[from] = b - value;
            totalSupply     -= value;
        }
        emit Transfer(from, address(0), value);
    }
}


interface IStrategy {
    function deposit() external payable;
    function withdraw(uint256 assets, address to) external returns (uint256);
    function totalAssets() external view returns (uint256);
}

contract YieldVaultWithPoints is ERC20Shares, Ownable, ReentrancyGuard {
    /* ----------------------------- Vault config ----------------------------- */
    bool    public paused;
    uint16  public feeBps;        
    uint256 public feeAccrued;    

    IStrategy public strategy;    


    uint256 public pointsPerSecond;

    uint256 public accPointsPerShare;
    uint256 public lastUpdate; 

    mapping(address => uint256) public points;     
    mapping(address => uint256) public rewardDebt; 

    event Deposit(address indexed user, uint256 assetsIn, uint256 sharesMinted);
    event Withdraw(address indexed user, uint256 sharesBurned, uint256 assetsOut);
    event PointsAdded(address indexed user, uint256 amount);
    event SetPaused(bool v);
    event SetFeeBps(uint16 bps);
    event SetStrategy(address indexed s);
    event SetPointsPerSecond(uint256 pps);
    event SweepFees(address indexed to, uint256 amount);

    constructor() ERC20Shares("YieldUSDC Vault Share", "yUSDC") {
        // default: 0 pointPerSecond, owner harus set manual
        lastUpdate = block.timestamp;
    }


    function totalAssets() public view returns (uint256) {
        if (address(strategy) == address(0)) return 0;
        return strategy.totalAssets();
    }

    function convertToShares(uint256 assets) public view returns (uint256) {
        uint256 ts = totalSupply;
        uint256 ta = totalAssets();
        if (ts == 0 || ta == 0) {
            return assets;
        }
        return (assets * ts) / ta;
    }

    function convertToAssets(uint256 shares) public view returns (uint256) {
        uint256 ts = totalSupply;
        uint256 ta = totalAssets();
        if (ts == 0 || ta == 0) return 0;
        return (shares * ta) / ts;
    }

    function pendingPoints(address user) external view returns (uint256) {
        uint256 _accPointsPerShare = accPointsPerShare;
        uint256 _lastUpdate        = lastUpdate;
        uint256 _pointsPerSecond   = pointsPerSecond;
        uint256 ts                 = totalSupply;

        if (ts != 0 && _lastUpdate != 0) {
            uint256 dt = block.timestamp - _lastUpdate;
            if (dt > 0 && _pointsPerSecond > 0) {
                uint256 totalNewPoints = dt * _pointsPerSecond;
                _accPointsPerShare += (totalNewPoints * 1e18) / ts;
            }
        }

        uint256 userShares = balanceOf[user];
        uint256 accumulated = (userShares * _accPointsPerShare) / 1e18;
        uint256 debt        = rewardDebt[user];
        if (accumulated < debt) return 0;
        return accumulated - debt;
    }


    function setPaused(bool v) external onlyOwner {
        paused = v;
        emit SetPaused(v);
    }

    function setFeeBps(uint16 bps) external onlyOwner {
        require(bps <= 1000, "FEE_HIGH"); 
        feeBps = bps;
        emit SetFeeBps(bps);
    }

    function setStrategy(address s) external onlyOwner {
        require(s != address(0), "STRAT_ZERO");
        strategy = IStrategy(s);
        emit SetStrategy(s);
    }

    function setPointsPerSecond(uint256 pps) external onlyOwner {
        _updateGlobal();
        pointsPerSecond = pps;
        emit SetPointsPerSecond(pps);
    }

    function sweepFees(address payable to) external onlyOwner nonReentrant {
        require(to != address(0), "TO_ZERO");
        uint256 amt = feeAccrued;
        feeAccrued = 0;
        (bool ok, ) = to.call{ value: amt }("");
        require(ok, "FEE_XFER");
        emit SweepFees(to, amt);
    }


    function _updateGlobal() internal {
        if (lastUpdate == 0) {
            lastUpdate = block.timestamp;
            return;
        }

        uint256 ts = totalSupply;
        if (ts == 0) {
            lastUpdate = block.timestamp;
            return;
        }

        uint256 dt = block.timestamp - lastUpdate;
        if (dt == 0 || pointsPerSecond == 0) {
            lastUpdate = block.timestamp;
            return;
        }

        uint256 totalNewPoints = dt * pointsPerSecond;
        accPointsPerShare += (totalNewPoints * 1e18) / ts;
        lastUpdate = block.timestamp;
    }

    function _updateUser(address user) internal {
        _updateGlobal();

        uint256 userShares = balanceOf[user];
        if (userShares == 0) {
            rewardDebt[user] = 0;
            return;
        }

        uint256 accumulated = (userShares * accPointsPerShare) / 1e18;
        uint256 debt        = rewardDebt[user];

        if (accumulated > debt) {
            uint256 pending = accumulated - debt;
            points[user] += pending;
            emit PointsAdded(user, pending);
        }

        // set debt baru sesuai posisi sekarang
        rewardDebt[user] = accumulated;
    }


    function deposit(address receiver) external payable nonReentrant returns (uint256 shares) {
        require(!paused, "PAUSED");
        require(msg.value > 0, "ZERO_ASSETS");
        require(address(strategy) != address(0), "NO_STRATEGY");

        _updateUser(receiver);

        uint256 fee = (msg.value * feeBps) / 10_000;
        uint256 net = msg.value - fee;
        if (fee > 0) {
            feeAccrued += fee;
        }

        shares = convertToShares(net);
        require(shares > 0, "ZERO_SHARES");

        _mint(receiver, shares);

        uint256 acc = (balanceOf[receiver] * accPointsPerShare) / 1e18;
        rewardDebt[receiver] = acc;

        strategy.deposit{ value: net }();

        emit Deposit(receiver, msg.value, shares);
    }

    function withdraw(uint256 shares, address payable receiver) external nonReentrant returns (uint256 assets) {
        require(shares > 0, "ZERO_SHARES");
        require(receiver != address(0), "RCV_ZERO");
        require(address(strategy) != address(0), "NO_STRATEGY");

        _updateUser(msg.sender);

        _burn(msg.sender, shares);

        assets = convertToAssets(shares);
        require(assets > 0, "ZERO_ASSETS");

        uint256 acc = (balanceOf[msg.sender] * accPointsPerShare) / 1e18;
        rewardDebt[msg.sender] = acc;

        uint256 received = strategy.withdraw(assets, receiver);
        require(received >= assets, "BAD_WITHDRAW");

        emit Withdraw(msg.sender, shares, assets);
    }

    receive() external payable {}
}

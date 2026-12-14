// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/*
 * DariusCoin
 *
 * The token DariusLaunch deploys. Deliberately the most boring ERC-20 that
 * can exist, because every field a launch token does NOT have is a way it
 * cannot be used against the people who buy it:
 *
 *   no owner            - nothing to renounce, nothing to forget to renounce
 *   no mint after birth - totalSupply is immutable and set in the constructor
 *   no burn-from        - nobody can destroy someone else's balance
 *   no fee on transfer  - what you send is what arrives
 *   no pause, no blacklist, no max-wallet, no cooldown, no upgrade path
 *
 * `launcher` and `factory` are recorded so a reader can prove where a coin came
 * from without trusting an index: a coin whose factory() is not the deployed
 * DariusLaunch was not launched here, whatever a website says about it.
 *
 * Transfers to the zero address revert, as they do in every audited ERC-20.
 * Burning is still possible - send to 0x…dEaD, which is what "burned" means
 * everywhere else - it just cannot happen by pasting the wrong address.
 */
contract DariusCoin {
    string public name;
    string public symbol;
    uint8 public constant decimals = 18;

    uint256 public immutable totalSupply;

    /// Who asked for this coin, and the factory that made it. Both immutable.
    address public immutable launcher;
    address public immutable factory;

    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

    error InsufficientBalance();
    error InsufficientAllowance();
    error ZeroAddress();

    constructor(string memory name_, string memory symbol_, uint256 supply, address mintTo, address who) {
        name = name_;
        symbol = symbol_;
        totalSupply = supply;
        launcher = who;
        factory = msg.sender;
        balanceOf[mintTo] = supply;
        emit Transfer(address(0), mintTo, supply);
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        return _move(msg.sender, to, amount);
    }

    /**
     * @dev An allowance of type(uint256).max is treated as infinite and is not
     *      decremented, which is what every major token does and what routers
     *      assume when they ask for one approval and then swap forever.
     */
    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) {
            if (allowed < amount) revert InsufficientAllowance();
            unchecked {
                allowance[from][msg.sender] = allowed - amount;
            }
        }
        return _move(from, to, amount);
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function _move(address from, address to, uint256 amount) private returns (bool) {
        if (to == address(0)) revert ZeroAddress();
        uint256 balance = balanceOf[from];
        if (balance < amount) revert InsufficientBalance();
        unchecked {
            balanceOf[from] = balance - amount;
            balanceOf[to] += amount;
        }
        emit Transfer(from, to, amount);
        return true;
    }
}

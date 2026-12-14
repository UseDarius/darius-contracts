// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {DariusKeys} from "../src/DariusKeys.sol";

/*
 * Shared actors for the DariusKeys suites. Not a test file itself (no .t.sol)
 * so forge does not try to collect it.
 */

/// An account whose receive() always reverts. Stands in for a fee recipient
/// or a trader that cannot take ETH - the case that must never block a trade.
contract RevertingReceiver {
    receive() external payable {
        revert("no thanks");
    }

    /// Act as msg.sender for any call, so the reverting account can create,
    /// buy, post and try to withdraw like anyone else.
    function exec(address target, bytes calldata data, uint256 value)
        external
        payable
        returns (bytes memory)
    {
        (bool ok, bytes memory ret) = target.call{value: value}(data);
        if (!ok) {
            // bubble the exact revert data so tests can match the selector
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
        return ret;
    }
}

/// A plain account that accepts ETH, for the same forwarding when the caller
/// must be a contract that CAN be paid (e.g. to prove the happy path).
contract PayableActor {
    receive() external payable {}

    function exec(address target, bytes calldata data, uint256 value)
        external
        payable
        returns (bytes memory)
    {
        (bool ok, bytes memory ret) = target.call{value: value}(data);
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
        return ret;
    }
}

/// Minimal ERC721 ownerOf, etched at the canonical position manager address
/// for the pledge tests. ownerOf reverts for an unknown id like the real
/// NonfungiblePositionManager does.
contract MockPosm {
    mapping(uint256 => address) internal _owners;

    function setOwner(uint256 tokenId, address owner) external {
        _owners[tokenId] = owner;
    }

    function ownerOf(uint256 tokenId) external view returns (address) {
        address o = _owners[tokenId];
        require(o != address(0), "ERC721: invalid token ID");
        return o;
    }
}

/**
 * Re-enters the keys contract from inside the ETH it receives.
 *
 * mode 1: on receive, call sell()      (attack from a buy refund or a sell payout)
 * mode 2: on receive, call claim()     (attack from a claim payout)
 * mode 3: on receive, call withdraw()
 *
 * `swallow` decides whether the inner revert is caught (so the outer call can
 * succeed and the test can read the recorded error) or bubbled (so the outer
 * call fails EthTransferFailed, proving the refund path is the one that broke).
 */
contract Reenterer {
    DariusKeys public keys;
    uint256 public mode;
    uint256 public subjectId;
    bool public swallow;
    bytes4 public lastError;
    uint256 public entered;

    constructor(DariusKeys keys_) {
        keys = keys_;
    }

    function arm(uint256 mode_, uint256 subjectId_, bool swallow_) external {
        mode = mode_;
        subjectId = subjectId_;
        swallow = swallow_;
        lastError = 0;
        entered = 0;
    }

    function buy(uint256 id, uint256 amount) external payable {
        keys.buy{value: msg.value}(id, amount);
    }

    function sell(uint256 id, uint256 amount) external {
        keys.sell(id, amount, 0);
    }

    function claim(uint256 id) external {
        keys.claim(id);
    }

    function withdraw() external {
        keys.withdraw();
    }

    receive() external payable {
        entered++;
        if (entered > 1) return; // one attempt per outer call is enough to prove it
        bool ok;
        bytes memory ret;
        if (mode == 1) {
            (ok, ret) = address(keys).call(abi.encodeCall(DariusKeys.sell, (subjectId, 1, 0)));
        } else if (mode == 2) {
            (ok, ret) = address(keys).call(abi.encodeCall(DariusKeys.claim, (subjectId)));
        } else if (mode == 3) {
            (ok, ret) = address(keys).call(abi.encodeCall(DariusKeys.withdraw, ()));
        } else {
            return;
        }
        if (!ok) {
            // forge-lint: disable-next-line(unsafe-typecast)
            if (ret.length >= 4) lastError = bytes4(ret); // the selector is the first 4 bytes by definition
            if (!swallow) {
                assembly {
                    revert(add(ret, 32), mload(ret))
                }
            }
        }
    }
}

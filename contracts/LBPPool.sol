// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { UD60x18, ud, pow } from "@prb/math/src/UD60x18.sol";
import "hardhat/console.sol";

contract LBPPool is ReentrancyGuard{
    using Math for uint256;
    uint256 ONE = 1e18;

    struct Pool {
        address projectToken;
        address quoteToken;
        uint256 quoteTokenBalance;
        uint256 projectTokenBalance;
        uint256 initialWeight;
        uint256 finalWeight;
        uint256 startTime;
        uint256 endTime;
        uint256 vestingPeriod;
        bool isInitialized;
    }

    struct TokenVested {
        address owner;
        address token;
        uint256 amount;
        uint256 startTime;
        uint256 vestingPeriod;
        bool isClaimed;
    }

    mapping(bytes32 => Pool) public pools;
    mapping(bytes32 => mapping(address => TokenVested)) public tokenVested;

    event PoolCreated(bytes32 poolId, address projectToken, address quoteToken, uint256 initialWeight, uint256 finalWeight, uint256 startTime, uint256 endTime);
    event ProjectTokenBought(bytes32 poolId, address buyer, uint256 projectTokenAmount, uint256 quoteTokenAmount);
    event VestTokenClaim(bytes32 poolId, address indexed user, address token, uint256 amount);

    constructor() {
        // constructor
    }

    function createPool(
        address projectToken,
        address quoteToken,
        uint256 quoteTokenAmount,
        uint256 projectTokenAmount,
        uint256 initialWeight,
        uint256 finalWeight,
        uint256 startTime,
        uint256 endTime,
        uint256 vestingPeriod
    ) public nonReentrant {
        require(quoteToken != address(0), "Quote token must be a valid address");
        require(projectToken != address(0), "Project token must be a valid address");
        require(projectTokenAmount > 0, "Project token amount must be greater than 0");
        require(quoteTokenAmount > 0, "Quote token amount must be greater than 0");
        require(IERC20(projectToken).balanceOf(msg.sender) >= projectTokenAmount, "Insufficient project token balance");
        require(IERC20(quoteToken).balanceOf(msg.sender) >= quoteTokenAmount, "Insufficient quote token balance");
        require(projectToken != quoteToken, "Project token and quote token must be different");

        require(initialWeight < ONE, "Initial weight must be less than 1");
        require(finalWeight < ONE, "Final weight must be less than 1");
        require(initialWeight > finalWeight, "Weight must decay");

        require(startTime < endTime, "Start time must be before end time");
        require(startTime > block.timestamp, "Start time must be in the future");
        require(endTime > block.timestamp, "End time must be in the future");
        
        bytes32 poolId = getPoolId(projectToken, quoteToken);
        require(pools[poolId].isInitialized == false, "Pool already exists");

        IERC20(projectToken).transferFrom(msg.sender, address(this), projectTokenAmount);
        IERC20(quoteToken).transferFrom(msg.sender, address(this), quoteTokenAmount);

        pools[poolId] = Pool(projectToken, quoteToken, quoteTokenAmount, projectTokenAmount, initialWeight, finalWeight, startTime, endTime, vestingPeriod, true);
        emit PoolCreated(poolId, projectToken, quoteToken, initialWeight, finalWeight, startTime, endTime);
    }

    function getPool(bytes32 poolId) public view returns (Pool memory) {
        return pools[poolId];
    }

    function getPoolId(address projectToken, address quoteToken) public pure returns (bytes32) {
        return keccak256(abi.encode(projectToken, quoteToken));
    }

    function swapQuoteToProjectToken(bytes32 poolId, uint256 quoteTokenAmount) public nonReentrant {
        Pool storage pool = pools[poolId];
        (uint256 projectTokenWeight, ) = getCurrentWeights(poolId);
        require(projectTokenWeight >= pool.finalWeight, "sales has ended");
        require(block.timestamp >= pool.startTime, "Pool not started");
        require(block.timestamp <= pool.endTime, "Pool ended");
        require(quoteTokenAmount > 0, "Quote token amount must be greater than 0");

        require(IERC20(pool.quoteToken).balanceOf(msg.sender) >= quoteTokenAmount, "Insufficient quote token balance");
        uint256 projectTokenBought = getQuoteToProjectTokenAmount(poolId, quoteTokenAmount);
        require(IERC20(pool.projectToken).balanceOf(address(this)) >= projectTokenBought && pool.projectTokenBalance >= projectTokenBought, "Insufficient project token balance in pool");

        // // console.log("projectTokenBalance: %d, projectTokenBought: %d", IERC20(pool.projectToken).balanceOf(address(this)), projectTokenBought);
        _updatePoolBalances(poolId, projectTokenBought, quoteTokenAmount);

        IERC20(pool.quoteToken).transferFrom(msg.sender, address(this), quoteTokenAmount);

        if(tokenVested[poolId][msg.sender].owner != msg.sender){
            tokenVested[poolId][msg.sender] = TokenVested(msg.sender, pool.projectToken, projectTokenBought, block.timestamp, pool.vestingPeriod, false);
        }else {
            tokenVested[poolId][msg.sender].amount += projectTokenBought;
        }
        emit ProjectTokenBought(poolId, msg.sender, projectTokenBought, quoteTokenAmount);
    }

    function _updatePoolBalances(bytes32 poolId, uint256 projectTokenAmount, uint256 quoteTokenAmount) internal {
        Pool storage pool = pools[poolId];
        (bool successAdd, uint256 newQuoteBalance) = Math.tryAdd(pool.quoteTokenBalance, quoteTokenAmount);
        require(successAdd, "Quote token balance overflow");
        pool.quoteTokenBalance = newQuoteBalance;
        (bool successSub, uint256 newProjectBalance) = Math.trySub(pool.projectTokenBalance, projectTokenAmount);
        require(successSub, "Project token balance underflow");
        pool.projectTokenBalance = newProjectBalance;
        pools[poolId] = pool;
    }

    function getCurrentWeights(bytes32 poolId) public view returns (uint256, uint256) {
        Pool storage pool = pools[poolId];
        uint256 startWeightA = pool.initialWeight;
        uint256 endWeightA = pool.finalWeight;
        if (block.timestamp <= pool.startTime) {
            (, uint256 result) = Math.trySub(ONE, startWeightA);
            return (startWeightA, result);
        }
        if (block.timestamp >= pool.endTime){
            (, uint256 result) = Math.trySub(ONE, endWeightA);
            return (endWeightA, result);
        }

        (bool successElapsed, uint256 elapsed) = Math.trySub(block.timestamp, pool.startTime);
        require(successElapsed, "Time calculation underflow");
        (bool successDuration, uint256 duration) = Math.trySub(pool.endTime, pool.startTime);
        require(successDuration, "Duration calculation underflow");

        (bool successDelta, uint256 weightDelta) = Math.trySub(startWeightA, endWeightA);
        require(successDelta, "Weight delta calculation underflow");

        uint256 weightChange = Math.mulDiv(weightDelta, elapsed, duration);
        (, uint256 projectTokenWeight) = Math.trySub(startWeightA, weightChange);
        (, uint256 quoteTokenWeight) = Math.trySub(ONE, projectTokenWeight);
        
        return (projectTokenWeight, quoteTokenWeight);
    }

    function getQuoteToProjectTokenAmount(bytes32 poolId, uint256 quoteTokenAmount) public view returns (uint256 projectTokenBought) {
        Pool storage pool = pools[poolId];

        (uint256 currentProjectTokenWeight, uint256 quoteTokenWeight) = getCurrentWeights(poolId);

        uint256 Bin = pool.quoteTokenBalance;
        uint256 Bout = pool.projectTokenBalance;

        require(Bin > 0 && Bout > 0, "empty pool");

        // ratio = Bin / (Bin + amountIn)
        UD60x18 ratio = ud(Bin * ONE).div(ud((Bin + quoteTokenAmount) * ONE));

        // exponent = wIn / wOut
        UD60x18 exponent = ud(quoteTokenWeight).div(ud(currentProjectTokenWeight));

        UD60x18 powered = ratio.pow(exponent);

        uint256 newProjectBalance =
            ud(Bout * ONE).mul(powered).unwrap() / ONE;

        projectTokenBought = Bout - newProjectBalance;
        // console.log(projectTokenBought);
    }


    function claimVestedTokens(bytes32 poolId) external {
        TokenVested storage vestedPosition = tokenVested[poolId][msg.sender];
        require(vestedPosition.owner == msg.sender, "position not found");
        require(!vestedPosition.isClaimed, "position already claimed");
        require(vestedPosition.amount > 0, "insufficient amount");
        require(block.timestamp >= vestedPosition.startTime, "vesting not start");
        (bool successVest, uint256 vestingEndTime) = Math.tryAdd(vestedPosition.startTime, vestedPosition.vestingPeriod);
        require(successVest, "Vesting end time calculation overflow");
        require(block.timestamp >= vestingEndTime, "vesting period not ended");
        require(IERC20(vestedPosition.token).balanceOf(address(this)) >= vestedPosition.amount, "insufficient vault balance");

        vestedPosition.isClaimed = true;
        IERC20(vestedPosition.token).transfer(vestedPosition.owner, vestedPosition.amount);
        emit VestTokenClaim(poolId, vestedPosition.owner, vestedPosition.token, vestedPosition.amount);
    }
}
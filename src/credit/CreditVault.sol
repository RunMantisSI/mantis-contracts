// SPDX-License-Identifier: MIT
// Deterministic deposit forwarding derived from Moth (2026); see LICENSE-Moth.txt.
pragma solidity 0.8.35;

import {CreditAsset, ICreditAsset} from "./CreditAsset.sol";
import {CreditClaims, Withdrawal} from "./CreditClaims.sol";
import {DepositForwarder} from "./DepositForwarder.sol";

struct ProviderCharge {
    address wallet;
    uint256 amount;
}

/// @notice Custodies USDC deposits and settled trading-fee funds in separate reserves.
contract CreditVault {
    using CreditAsset for ICreditAsset;

    uint256 public constant MAX_WITHDRAWALS = 64;
    uint256 public constant MAX_PROVIDER_CHARGES = 64;

    ICreditAsset public immutable usdc;
    address public immutable administrator;
    address public immutable providerTreasury;
    CreditClaims public immutable claims;
    address private immutable forwarderImplementation;

    address public accountant;
    address public feeSource;
    uint256 public depositReserve;
    uint256 public holderReserve;
    mapping(address => uint256) public deposited;
    mapping(address => uint256) public depositSpendCeiling;
    mapping(address => uint256) public depositSpent;
    mapping(address => uint256) public depositWithdrawals;
    mapping(bytes32 => bool) public usedOperation;
    bool private locked;

    error Unauthorized();
    error InvalidAsset();
    error InvalidAddress();
    error InvalidAmount();
    error InsufficientReserve();
    error InvalidOperation();
    error OperationAlreadyUsed();
    error InvalidWithdrawalBatch();
    error InvalidProviderBatch();
    error UnattributedDeposits();
    error InsufficientWalletDeposits();
    error DepositSpendCeilingExceeded();
    error DepositDeploymentFailed();
    error ReentrantCall();

    event AccountantSet(address indexed accountant);
    event FeeSourceSet(address indexed feeSource);
    event Deposited(address indexed wallet, address indexed from, uint256 amount);
    event DepositSpendCeilingSet(address indexed wallet, uint256 cumulativeAmount);
    event HolderFunded(address indexed source, uint256 amount);
    event WithdrawalPublished(bytes32 indexed batchId, address indexed wallet, uint256 deposits, uint256 holder);
    event ProviderSettled(bytes32 indexed settlementId, uint256 deposits, uint256 holder);

    modifier onlyAdministrator() {
        if (msg.sender != administrator) revert Unauthorized();
        _;
    }

    modifier onlyAccountant() {
        if (msg.sender != accountant) revert Unauthorized();
        _;
    }

    modifier nonReentrant() {
        if (locked) revert ReentrantCall();
        locked = true;
        _;
        locked = false;
    }

    constructor(address usdc_, address administrator_, address accountant_, address providerTreasury_) {
        if (usdc_.code.length == 0 || ICreditAsset(usdc_).decimals() != 6) revert InvalidAsset();
        if (
            administrator_ == address(0) || accountant_ == address(0) || providerTreasury_ == address(0)
                || providerTreasury_ == address(this)
        ) {
            revert InvalidAddress();
        }

        usdc = ICreditAsset(usdc_);
        administrator = administrator_;
        accountant = accountant_;
        providerTreasury = providerTreasury_;
        claims = new CreditClaims(usdc);
        if (providerTreasury_ == address(claims)) revert InvalidAddress();
        forwarderImplementation = address(new DepositForwarder(usdc, address(this)));
    }

    function setAccountant(address accountant_) external onlyAdministrator {
        if (accountant_ == address(0)) revert InvalidAddress();
        accountant = accountant_;
        emit AccountantSet(accountant_);
    }

    function setFeeSource(address source) external onlyAdministrator {
        if (source == address(0) || source == address(this) || source == address(claims)) revert InvalidAddress();
        feeSource = source;
        emit FeeSourceSet(source);
    }

    /// @notice Deposit from and attribute funds to the calling wallet.
    function deposit(uint256 amount) external nonReentrant {
        _deposit(amount);
    }

    /// @notice Deposit and set a cumulative spend ceiling for this wallet's USDC deposits.
    function depositWithSpendCeiling(uint256 amount, uint256 cumulativeAmount) external nonReentrant {
        _deposit(amount);
        _setDepositSpendCeiling(cumulativeAmount);
    }

    /// @notice Set the maximum cumulative deposit-funded charges the accountant can remit.
    function setDepositSpendCeiling(uint256 cumulativeAmount) external nonReentrant {
        _setDepositSpendCeiling(cumulativeAmount);
    }

    /// @notice The address reserved for USDC sent by a different payer to fund this wallet.
    function depositAddress(address wallet) public view returns (address) {
        _validateWallet(wallet);
        return _forwarderAddress(_walletSalt(wallet), keccak256(_cloneCode()));
    }

    /// @notice Sweep and attribute USDC received at a wallet's deposit address.
    function sweepDeposit(address wallet) external nonReentrant returns (uint256 amount) {
        _validateWallet(wallet);

        bytes32 salt = _walletSalt(wallet);
        bytes memory code = _cloneCode();
        address forwarder = _forwarderAddress(salt, keccak256(code));
        amount = usdc.balanceOf(forwarder);
        if (amount == 0) return 0;

        _creditDeposit(wallet, forwarder, amount);
        if (forwarder.code.length == 0) {
            address created;
            assembly ("memory-safe") {
                created := create2(0, add(code, 0x20), mload(code), salt)
            }
            if (created != forwarder) revert DepositDeploymentFailed();
        }
        DepositForwarder(forwarder).flush(amount);
    }

    /// @notice Pull exact USDC proceeds from the configured fee source.
    function fundHolderPool(uint256 amount) external nonReentrant {
        if (msg.sender != feeSource) revert Unauthorized();
        if (amount == 0) revert InvalidAmount();
        holderReserve += amount;
        emit HolderFunded(msg.sender, amount);
        usdc.pull(msg.sender, amount);
    }

    /// @notice Prefund a bounded set of irreversible withdrawal rights.
    /// @dev Entries must be sorted by ascending wallet address. The accountant first reserves the
    /// eligible amounts in the account ledger under the same batch identity.
    function publishWithdrawals(bytes32 batchId, Withdrawal[] calldata withdrawals)
        external
        nonReentrant
        onlyAccountant
    {
        _startOperation(batchId);
        if (withdrawals.length == 0 || withdrawals.length > MAX_WITHDRAWALS) revert InvalidWithdrawalBatch();

        uint256 deposits = 0;
        uint256 holder = 0;
        address previous = address(0);
        for (uint256 i; i < withdrawals.length; ++i) {
            Withdrawal calldata item = withdrawals[i];
            if (
                uint160(item.wallet) <= uint160(previous) || item.wallet == address(this)
                    || item.wallet == address(claims) || (item.deposits == 0 && item.holder == 0)
            ) {
                revert InvalidWithdrawalBatch();
            }
            previous = item.wallet;
            if (item.deposits != 0) {
                _checkWalletDeposits(item.wallet, item.deposits);
                depositWithdrawals[item.wallet] += item.deposits;
            }
            deposits += item.deposits;
            holder += item.holder;
            emit WithdrawalPublished(batchId, item.wallet, item.deposits, item.holder);
        }

        _debit(deposits, holder);
        uint256 total = deposits + holder;
        usdc.send(address(claims), total);
        claims.record(total, withdrawals);
    }

    /// @notice Remit finalized charges from the holder reserve to the fixed provider settlement treasury.
    function settleProvider(bytes32 settlementId, uint256 deposits, uint256 holder)
        external
        nonReentrant
        onlyAccountant
    {
        _startOperation(settlementId);
        if (deposits != 0) revert UnattributedDeposits();
        if (holder == 0) revert InvalidAmount();
        _settleProvider(settlementId, 0, holder);
    }

    /// @notice Remit finalized charges against wallet-approved deposits and the holder reserve.
    /// @dev Each deposit charge is the aggregate for one wallet. Entries must be sorted by ascending wallet.
    function settleProviderCharges(bytes32 settlementId, ProviderCharge[] calldata charges, uint256 holder)
        external
        nonReentrant
        onlyAccountant
    {
        _startOperation(settlementId);
        if (charges.length == 0 || charges.length > MAX_PROVIDER_CHARGES) revert InvalidProviderBatch();

        uint256 deposits = 0;
        address previous = address(0);
        for (uint256 i; i < charges.length; ++i) {
            ProviderCharge calldata charge = charges[i];
            if (uint160(charge.wallet) <= uint160(previous) || charge.amount == 0) revert InvalidProviderBatch();
            previous = charge.wallet;
            _checkWalletDeposits(charge.wallet, charge.amount);
            uint256 cumulative = depositSpent[charge.wallet] + charge.amount;
            if (cumulative > depositSpendCeiling[charge.wallet]) revert DepositSpendCeilingExceeded();
            depositSpent[charge.wallet] = cumulative;
            deposits += charge.amount;
        }
        _settleProvider(settlementId, deposits, holder);
    }

    function _settleProvider(bytes32 settlementId, uint256 deposits, uint256 holder) private {
        _debit(deposits, holder);
        emit ProviderSettled(settlementId, deposits, holder);
        usdc.send(providerTreasury, deposits + holder);
    }

    function _deposit(uint256 amount) private {
        if (amount == 0) revert InvalidAmount();
        _creditDeposit(msg.sender, msg.sender, amount);
        usdc.pull(msg.sender, amount);
    }

    function _setDepositSpendCeiling(uint256 cumulativeAmount) private {
        if (cumulativeAmount > deposited[msg.sender] - depositWithdrawals[msg.sender]) {
            revert InsufficientWalletDeposits();
        }
        depositSpendCeiling[msg.sender] = cumulativeAmount;
        emit DepositSpendCeilingSet(msg.sender, cumulativeAmount);
    }

    function _checkWalletDeposits(address wallet, uint256 amount) private view {
        if (amount > deposited[wallet] - depositWithdrawals[wallet] - depositSpent[wallet]) {
            revert InsufficientWalletDeposits();
        }
    }

    function _startOperation(bytes32 id) private {
        if (id == bytes32(0)) revert InvalidOperation();
        if (usedOperation[id]) revert OperationAlreadyUsed();
        usedOperation[id] = true;
    }

    function _debit(uint256 deposits, uint256 holder) private {
        if (
            deposits > depositReserve || holder > holderReserve
                || usdc.balanceOf(address(this)) < depositReserve + holderReserve
        ) {
            revert InsufficientReserve();
        }
        depositReserve -= deposits;
        holderReserve -= holder;
    }

    function _creditDeposit(address wallet, address from, uint256 amount) private {
        deposited[wallet] += amount;
        depositReserve += amount;
        emit Deposited(wallet, from, amount);
    }

    function _validateWallet(address wallet) private view {
        if (wallet == address(0) || wallet == address(this) || wallet == address(claims)) revert InvalidAddress();
    }

    function _walletSalt(address wallet) private pure returns (bytes32) {
        return bytes32(uint256(uint160(wallet)));
    }

    function _forwarderAddress(bytes32 salt, bytes32 codeHash) private view returns (address) {
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), salt, codeHash)))));
    }

    function _cloneCode() private view returns (bytes memory) {
        return abi.encodePacked(
            hex"3d602d80600a3d3981f3363d3d373d3d3d363d73", forwarderImplementation, hex"5af43d82803e903d91602b57fd5bf3"
        );
    }
}

// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {ERC1967Proxy} from "./ERC1967Proxy.sol";
import {StockAccountStrategy} from "./StockAccountStrategy.sol";
import {IMamoStrategyRegistry} from "./interfaces/IMamoStrategyRegistry.sol";
import {IStockAccountRegistry} from "./interfaces/IStockAccountRegistry.sol";
import {IStockAccountStrategy} from "./interfaces/IStockAccountStrategy.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {Create2} from "@openzeppelin/contracts/utils/Create2.sol";

/**
 * @title IndexedStockAccountStrategyFactory
 * @notice Factory that deploys StockAccountStrategy accounts at deterministic addresses, one per user and index,
 *         so a user can hold more than one
 */
contract IndexedStockAccountStrategyFactory is AccessControl {
    bytes32 public constant BACKEND_ROLE = keccak256("BACKEND_ROLE");

    /// @notice Indices run from 0 to INDEX_LIMIT - 1
    /// @dev Bounds creation per user and implementation, not the accounts a user holds
    uint256 public constant INDEX_LIMIT = 10;

    IMamoStrategyRegistry public immutable mamoStrategyRegistry;
    address public immutable stockRegistry;
    address public immutable asset;
    address public immutable cowSettlement;
    uint256 public immutable strategyTypeId;

    event StrategyCreated(address indexed user, address indexed strategy, uint256 index);

    error ZeroAddress();
    error StrategyTypeIdNotSet();
    error NotBackendOrUser();
    error StrategyAlreadyExists(address strategy);
    error AssetMismatch();
    error ImplementationNotWhitelisted();
    error IndexOutOfRange(uint256 index);

    /**
     * @param admin Address to grant the DEFAULT_ADMIN_ROLE to
     * @param backend Address to grant the BACKEND_ROLE to
     * @param _mamoStrategyRegistry Address of the MamoStrategyRegistry contract
     * @param _stockRegistry Address of the StockAccountRegistry contract
     * @param _asset Address of the cash asset every account is denominated in
     * @param _cowSettlement Address of the CoW settlement contract
     * @param _strategyTypeId The strategy type ID assigned by the MamoStrategyRegistry
     */
    constructor(
        address admin,
        address backend,
        address _mamoStrategyRegistry,
        address _stockRegistry,
        address _asset,
        address _cowSettlement,
        uint256 _strategyTypeId
    ) {
        if (admin == address(0)) revert ZeroAddress();
        if (backend == address(0)) revert ZeroAddress();
        if (_mamoStrategyRegistry == address(0)) revert ZeroAddress();
        if (_stockRegistry == address(0)) revert ZeroAddress();
        if (_asset == address(0)) revert ZeroAddress();
        if (_cowSettlement == address(0)) revert ZeroAddress();
        if (_strategyTypeId == 0) revert StrategyTypeIdNotSet();
        if (_asset != IStockAccountRegistry(_stockRegistry).asset()) revert AssetMismatch();

        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(BACKEND_ROLE, backend);

        mamoStrategyRegistry = IMamoStrategyRegistry(_mamoStrategyRegistry);
        stockRegistry = _stockRegistry;
        asset = _asset;
        cowSettlement = _cowSettlement;
        strategyTypeId = _strategyTypeId;
    }

    /// @notice The implementation new accounts are deployed with: the registry's latest for this type id
    function strategyImplementation() public view returns (address) {
        return mamoStrategyRegistry.latestImplementationById(strategyTypeId);
    }

    /// @notice Returns the address at which a user's account at `index` is or would be deployed
    function computeStrategyAddress(address user, uint256 index) public view returns (address) {
        return Create2.computeAddress(_salt(user, index), keccak256(_proxyBytecode(strategyImplementation())));
    }

    /**
     * @notice Deploys and registers an account of a user, callable by the backend or the user
     * @param user The address that will own the account
     * @param entries The initial target basket
     * @param cashTargetBps The share of the account targeted to stay in the asset, in basis points
     * @param index Which of the user's accounts to create, below INDEX_LIMIT
     * @return strategy The address of the newly created account
     */
    function createStrategyForUser(
        address user,
        IStockAccountStrategy.BasketEntry[] calldata entries,
        uint16 cashTargetBps,
        uint256 index
    ) external returns (address strategy) {
        if (user == address(0)) revert ZeroAddress();
        if (!hasRole(BACKEND_ROLE, msg.sender) && msg.sender != user) revert NotBackendOrUser();
        if (index >= INDEX_LIMIT) revert IndexOutOfRange(index);

        address implementation = strategyImplementation();
        if (implementation == address(0)) revert ImplementationNotWhitelisted();

        bytes32 salt = _salt(user, index);
        bytes memory bytecode = _proxyBytecode(implementation);

        address predicted = Create2.computeAddress(salt, keccak256(bytecode));
        if (predicted.code.length != 0) revert StrategyAlreadyExists(predicted);

        strategy = Create2.deploy(0, salt, bytecode);

        StockAccountStrategy(payable(strategy))
            .initialize(
                StockAccountStrategy.InitParams({
                asset: asset,
                cashTargetBps: cashTargetBps,
                cowSettlement: cowSettlement,
                entries: entries,
                mamoStrategyRegistry: address(mamoStrategyRegistry),
                owner: user,
                stockRegistry: stockRegistry,
                strategyTypeId: strategyTypeId
            })
            );

        mamoStrategyRegistry.addStrategy(user, strategy);

        emit StrategyCreated(user, strategy, index);
    }

    function _salt(address user, uint256 index) private pure returns (bytes32) {
        return keccak256(abi.encode(user, index));
    }

    function _proxyBytecode(address implementation) private pure returns (bytes memory) {
        return abi.encodePacked(type(ERC1967Proxy).creationCode, abi.encode(implementation, ""));
    }
}

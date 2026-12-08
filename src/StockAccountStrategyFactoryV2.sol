// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {ERC1967Proxy} from "./ERC1967Proxy.sol";
import {StockAccountStrategy} from "./StockAccountStrategy.sol";
import {IMamoStrategyRegistry} from "./interfaces/IMamoStrategyRegistry.sol";
import {IStockAccountRegistry} from "./interfaces/IStockAccountRegistry.sol";
import {IStockAccountStrategy} from "./interfaces/IStockAccountStrategy.sol";
import {AccessControlEnumerable} from "@openzeppelin/contracts/access/extensions/AccessControlEnumerable.sol";
import {Create2} from "@openzeppelin/contracts/utils/Create2.sol";

/**
 * @title StockAccountStrategyFactoryV2
 * @notice Factory that deploys StockAccountStrategy accounts at deterministic addresses, several per user
 */
contract StockAccountStrategyFactoryV2 is AccessControlEnumerable {
    bytes32 public constant BACKEND_ROLE = keccak256("BACKEND_ROLE");

    IMamoStrategyRegistry public immutable mamoStrategyRegistry;
    address public immutable stockRegistry;
    address public immutable asset;
    address public immutable cowSettlement;
    uint256 public immutable strategyTypeId;

    /// @notice How many accounts this factory has created for a user; the next one is salted with this count
    mapping(address user => uint256) public strategiesCreated;

    /// @notice The most accounts this factory creates for one user, set by the admin
    uint256 public maxStrategiesPerUser = 10;

    event StrategyCreated(address indexed user, address indexed strategy);
    event MaxStrategiesPerUserSet(uint256 maxStrategiesPerUser);

    error ZeroAddress();
    error StrategyTypeIdNotSet();
    error NotBackendOrUser();
    error AssetMismatch();
    error ImplementationNotWhitelisted();
    error StrategyLimitReached(address user);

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

    /// @notice Sets how many accounts the factory creates for one user; 0 stops creation
    function setMaxStrategiesPerUser(uint256 newMax) external onlyRole(DEFAULT_ADMIN_ROLE) {
        maxStrategiesPerUser = newMax;
        emit MaxStrategiesPerUserSet(newMax);
    }

    /// @notice The implementation new accounts are deployed with: the registry's latest for this type id
    function strategyImplementation() public view returns (address) {
        return mamoStrategyRegistry.latestImplementationById(strategyTypeId);
    }

    /// @notice Returns the address at which the next account of a given user would be deployed
    function computeStrategyAddress(address user) public view returns (address) {
        return Create2.computeAddress(
            _salt(user, strategiesCreated[user]), keccak256(_proxyBytecode(strategyImplementation()))
        );
    }

    /**
     * @notice Deploys and registers a new account of a user, callable by the backend or the user
     * @param user The address that will own the account
     * @param entries The initial target basket
     * @param cashTargetBps The share of the account targeted to stay in the asset, in basis points
     * @return strategy The address of the newly created account
     */
    function createStrategyForUser(
        address user,
        IStockAccountStrategy.BasketEntry[] calldata entries,
        uint16 cashTargetBps
    ) external returns (address strategy) {
        if (user == address(0)) revert ZeroAddress();
        if (!hasRole(BACKEND_ROLE, msg.sender) && msg.sender != user) revert NotBackendOrUser();
        if (strategiesCreated[user] >= maxStrategiesPerUser) revert StrategyLimitReached(user);

        address implementation = strategyImplementation();
        if (implementation == address(0)) revert ImplementationNotWhitelisted();

        strategy = Create2.deploy(0, _salt(user, strategiesCreated[user]++), _proxyBytecode(implementation));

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

        emit StrategyCreated(user, strategy);
    }

    function _salt(address user, uint256 index) private pure returns (bytes32) {
        return keccak256(abi.encode(user, index));
    }

    function _proxyBytecode(address implementation) private pure returns (bytes memory) {
        return abi.encodePacked(type(ERC1967Proxy).creationCode, abi.encode(implementation, ""));
    }
}

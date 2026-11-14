// Common bootstrap was extracted before retiring the product slice runner.
// No product order, planner, outcome, retry or delivery executes from this path.
export '../../auth/auth_control_bootstrap.dart'
    show AuthControlBootstrap, ControlBootstrapResult, ControlBootstrapStatus;

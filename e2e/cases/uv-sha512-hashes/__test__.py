import colorama
import docopt
import wheel

assert hasattr(colorama, "Fore")
assert docopt.__version__ == "0.6.2", docopt.__version__
assert wheel.__version__ == "0.45.1", wheel.__version__

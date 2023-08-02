{-# LANGUAGE GADTs #-}
module Language.Two.Environment where

import Data.Map (Map)
import qualified Data.Map as Map
import Language.Two.AST
    ( Control
    , Object
    , Var )


data Environment where
    Environment ::
        { getDefs :: Map String Control
        , getVars :: Map Var Object
        , getSeed :: Int
        } -> Environment
    deriving (Show)
        
empty :: Environment
empty = Environment Map.empty Map.empty 0

getVar :: Var -> Environment -> Maybe Object
getVar var = Map.lookup var . getVars

setVar :: Var -> Object -> Environment -> Environment
setVar var obj env = env { getVars = Map.insert var obj (getVars env) }

getDef :: String -> Environment -> Maybe Control
getDef name = Map.lookup name . getDefs

setDef :: String -> Control -> Environment -> Environment
setDef name def env = env { getDefs = Map.insert name def (getDefs env) }

setSeed :: Int -> Environment -> Environment
setSeed seed env = env { getSeed = seed }

withSeed :: Monad m => Int -> m Environment -> (m Environment -> m Environment) ->  m Environment
withSeed seed m f = do
    env1 <- m
    env2 <- f . pure $ setSeed seed env1
    pure $ setSeed (getSeed env1) env2
